#!/usr/bin/env bash
# Shared helpers for the fck-nat scripts. Sourced, not run.
# Written for bash 3.2 (the macOS default) as well as newer versions.
# shellcheck disable=SC2034 # variables here are used by the scripts that source this file

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_DEPLOYMENT="${REPO_ROOT}/deployments/example"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'; C_RESET=$'\033[0m'
else
  C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""; C_RESET=""
fi

info()    { printf '%s\n' "${C_CYAN}==>${C_RESET} $*" >&2; }
warn()    { printf '%s\n' "${C_YELLOW}WARNING:${C_RESET} $*" >&2; }
die()     { printf '%s\n' "${C_RED}ERROR:${C_RESET} $*" >&2; exit 1; }
heading() { printf '\n%s\n' "${C_BOLD}$*${C_RESET}"; }

require() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but not on PATH. See README.md#prerequisites."
  done
}

# Prints the terraform output JSON for a deployment.
#   load_outputs <deployment_dir> [from_hook] [outputs_file]
# from_hook=1: we are inside Terragrunt's working directory (after_hook), so
# call the OpenTofu/Terraform binary Terragrunt itself used.
load_outputs() {
  local dir="$1" from_hook="${2:-0}" file="${3:-}"
  if [ -n "$file" ]; then
    cat "$file"
  elif [ "$from_hook" = "1" ]; then
    "${TG_CTX_TF_PATH:-tofu}" output -json
  else
    require terragrunt
    [ -f "${dir}/deployment.hcl" ] || die "No deployment.hcl in ${dir}"
    (cd "$dir" && TG_LOG_LEVEL=error TG_NO_TIPS=true terragrunt output -json)
  fi
}

# Reads one output value from the JSON held in $OUTPUTS.
out() {
  printf '%s' "$OUTPUTS" | jq -r --arg k "$1" '.[$k].value | if . == null then empty else . end'
}

# Classifies every route table in a VPC, one TSV line per table:
#   rtb_id  category  current_target  main(true/false)  subnets(csv)  azs(csv)  name
# Empty fields are "-" (bash's read collapses consecutive tabs).
# category is one of:
#   self     - route table of fck-nat's own public subnet: never touch it
#   done     - 0.0.0.0/0 already points at the fck-nat ENI
#   create   - no 0.0.0.0/0 route yet
#   replace  - 0.0.0.0/0 goes to a NAT gateway
#   blackhole- 0.0.0.0/0 points at something that no longer exists
#   public   - 0.0.0.0/0 goes to an internet gateway (public subnets)
#   other    - 0.0.0.0/0 goes elsewhere (transit gateway, VPN, peering, appliance...)
#   classify_route_tables <region> <vpc_id> <eni_id> <public_subnet_id>
classify_route_tables() {
  local region="$1" vpc="$2" eni="$3" public_subnet="$4" rts subnets
  rts="$(aws ec2 describe-route-tables --region "$region" \
    --filters "Name=vpc-id,Values=${vpc}" --output json)" || die "describe-route-tables failed"
  subnets="$(aws ec2 describe-subnets --region "$region" \
    --filters "Name=vpc-id,Values=${vpc}" --output json)" || die "describe-subnets failed"

  jq -r -n \
    --argjson rts "$rts" --argjson subnets "$subnets" \
    --arg eni "$eni" --arg pub "$public_subnet" '
    def target:
      .NatGatewayId // .TransitGatewayId // .VpcPeeringConnectionId // .GatewayId
      // .NetworkInterfaceId // .InstanceId // .CarrierGatewayId // .LocalGatewayId
      // .CoreNetworkArn // "unknown";

    ($subnets.Subnets | map({key: .SubnetId, value: .AvailabilityZone}) | from_entries) as $az
    | ([$rts.RouteTables[] | .Associations[]? | select(.SubnetId) | .SubnetId]) as $explicit
    | (($az | keys) - $explicit) as $implicit
    | $rts.RouteTables[]
    | (any(.Associations[]?; .Main == true)) as $main
    | ([.Associations[]? | select(.SubnetId) | .SubnetId] + (if $main then $implicit else [] end)) as $subs
    | (first(.Routes[]? | select(.DestinationCidrBlock == "0.0.0.0/0")) // null) as $def
    | (if $def == null then "-" else ($def | target | gsub("[^A-Za-z0-9:/._-]"; "?")) end) as $tgt
    | (if ($subs | index($pub)) != null then "self"
       elif $def == null then "create"
       elif $def.NetworkInterfaceId == $eni then "done"
       elif $def.State == "blackhole" then "blackhole"
       elif ($tgt | startswith("igw-")) then "public"
       elif ($tgt | startswith("nat-")) then "replace"
       else "other" end) as $cat
    | [ .RouteTableId, $cat, $tgt, ($main | tostring),
        (if ($subs | length) == 0 then "-" else ($subs | join(",")) end),
        (if ($subs | length) == 0 then "-" else ($subs | map($az[.] // "?") | unique | join(",")) end),
        ((.Tags // []) | map(select(.Key == "Name") | .Value | gsub("[[:cntrl:]]"; "?")) | first // "-") ]
    | @tsv'
}

# Maps a route target ID to the matching create-route/replace-route flag.
target_flag() {
  case "$1" in
    nat-*)  echo "--nat-gateway-id" ;;
    tgw-*)  echo "--transit-gateway-id" ;;
    pcx-*)  echo "--vpc-peering-connection-id" ;;
    eni-*)  echo "--network-interface-id" ;;
    i-*)    echo "--instance-id" ;;
    cagw-*) echo "--carrier-gateway-id" ;;
    lgw-*)  echo "--local-gateway-id" ;;
    arn:*)  echo "--core-network-arn" ;;
    *)      echo "--gateway-id" ;; # igw-, vgw-, vpce-
  esac
}

confirm() {
  local answer
  if [ ! -r /dev/tty ]; then
    die "No terminal to ask for confirmation. Re-run with --yes to proceed without asking."
  fi
  printf '%s [y/N] ' "$1" >/dev/tty
  read -r answer </dev/tty || answer=""
  case "$answer" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# ---- Interactive prompts ---------------------------------------------------
# All prompts read from and write to the terminal, so they work inside
# $(...) and inside Terragrunt hooks.

# True when a terminal is available to ask questions on.
have_tty() { { true </dev/tty; } 2>/dev/null; }

# ask "Question" [default]: prints the answer (the default on Enter).
ask() {
  local answer
  if [ -n "${2:-}" ]; then
    printf '%s [%s]: ' "$1" "$2" >/dev/tty
  else
    printf '%s: ' "$1" >/dev/tty
  fi
  IFS= read -r answer </dev/tty || answer=""
  printf '%s' "${answer:-${2:-}}"
}

# confirm_yes "Question": like confirm, but Enter means yes.
confirm_yes() {
  local answer
  printf '%s [Y/n] ' "$1" >/dev/tty
  read -r answer </dev/tty || answer=""
  case "$answer" in n|N|no|NO) return 1 ;; *) return 0 ;; esac
}

# choose "Title" <default number or ""> "option 1" "option 2" ...
# Prints the chosen number. Returns 1 if the user types q.
choose() {
  local title="$1" def="$2" n i answer opt
  shift 2
  n=$#
  printf '\n%s\n' "${C_BOLD}${title}${C_RESET}" >/dev/tty
  i=1
  for opt in "$@"; do
    printf '  %s%2d)%s %s\n' "$C_CYAN" "$i" "$C_RESET" "$opt" >/dev/tty
    i=$((i + 1))
  done
  while :; do
    if [ -n "$def" ]; then
      printf 'Choose 1-%d [%s]: ' "$n" "$def" >/dev/tty
    else
      printf 'Choose 1-%d: ' "$n" >/dev/tty
    fi
    read -r answer </dev/tty || return 1
    answer="${answer:-$def}"
    case "$answer" in
      q|Q|quit|exit) return 1 ;;
      ''|*[!0-9]*) ;;
      *) if [ "$answer" -ge 1 ] && [ "$answer" -le "$n" ]; then echo "$answer"; return 0; fi ;;
    esac
    printf 'Type a number from 1 to %d (q to quit).\n' "$n" >/dev/tty
  done
}

# ---- Keeping the old NAT gateway's public IP -------------------------------
# Whether something allow-lists the old address is remembered in
# <deployment>/.fck-nat/keep-ip ("<allocation id> <ip>", or "none") until make
# has moved it to fck-nat.

# nat_public_ips <region> <nat gateway id>...: "<allocation id> <ip> <nat id>"
# (tab separated) for each public address of those NAT gateways.
nat_public_ips() {
  local region="$1"
  shift
  aws ec2 describe-nat-gateways --region "$region" --nat-gateway-ids "$@" --output json | jq -r '
    .NatGateways[] | .NatGatewayId as $nat
    | .NatGatewayAddresses[]? | select(.PublicIp and .AllocationId)
    | [.AllocationId, .PublicIp, $nat] | @tsv'
}

# ask_keep_ip <lines from nat_public_ips>: prints "<allocation id> <ip>" for
# the address to keep, or "none". Returns 1 if the user types q.
ask_keep_ip() {
  local alloc ip nat i keep=() labels=()
  while IFS=$'\t' read -r alloc ip nat; do
    [ -n "$alloc" ] || continue
    keep+=("$alloc $ip")
    labels+=("$ip  ($nat)")
  done <<<"$1"
  if [ "${#keep[@]}" -eq 1 ]; then
    if confirm_yes "Does anything allow-list ${keep[0]#* } (firewalls, partners, APIs)? If unsure, say yes."; then
      echo "${keep[0]}"
    else
      echo none
    fi
    return 0
  fi
  i="$(choose "Does anything (firewalls, partners, APIs) allow-list one of these? fck-nat has one public IP, so it can keep one." "" \
    "${labels[@]}" "None of them")" || return 1
  if [ "$i" -le "${#keep[@]}" ]; then echo "${keep[$((i - 1))]}"; else echo none; fi
}

save_keep_ip() { # <deployment dir> <answer from ask_keep_ip>
  mkdir -p "$1/.fck-nat"
  printf '%s\n' "$2" >"$1/.fck-nat/keep-ip"
}

# Reads a quoted string setting from a deployment.hcl: hcl_value <file> <key>
hcl_value() {
  sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$1" | head -n 1
}
