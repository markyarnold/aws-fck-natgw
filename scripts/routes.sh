#!/usr/bin/env bash
# Prints (and optionally runs) the AWS CLI commands that send a VPC's private
# route tables' default route (0.0.0.0/0) to fck-nat, plus the commands that
# undo it. Runs automatically after every `terragrunt apply`.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

usage() {
  cat <<EOF
Usage: scripts/routes.sh [options]

Finds the private route tables in the fck-nat VPC and prints the exact
'aws ec2 create-route' / 'replace-route' commands to send 0.0.0.0/0 to the
fck-nat ENI, followed by the commands that undo them. Changes nothing unless
--apply is given, or you say yes to --ask.

Options:
  -d, --deployment DIR     Deployment folder (default: deployments/example)
  -r, --route-tables IDS   Comma-separated route table IDs to use instead of
                           auto-detection (e.g. rtb-aaa,rtb-bbb). Needed for
                           tables whose default route goes to a transit
                           gateway, VPN or appliance, which are skipped.
      --remove             Print commands that take fck-nat back OUT of every
                           route table that points at it (before destroy).
      --apply              Run the commands. Asks first; saves an undo script
                           in <deployment>/.fck-nat/ before changing anything.
      --ask                Show the changes in plain words and ask whether to
                           make them now (prints the commands instead when
                           there is no terminal). Used after every apply.
  -y, --yes                Do not ask for confirmation with --apply.
      --outputs-file FILE  Read 'terraform output -json' from FILE (testing).
  -h, --help               Show this help.
EOF
}

DEPLOYMENT="$DEFAULT_DEPLOYMENT"
SELECTED=""
MODE="add"
APPLY=0
ASK=0
YES=0
FROM_HOOK=0
OUTPUTS_FILE=""

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--deployment)   DEPLOYMENT="${2:?missing value for $1}"; shift 2 ;;
    -r|--route-tables) SELECTED="${2:?missing value for $1}"; shift 2 ;;
    --remove)          MODE="remove"; shift ;;
    --apply)           APPLY=1; shift ;;
    --ask)             ASK=1; shift ;;
    -y|--yes)          YES=1; shift ;;
    --from-hook)       FROM_HOOK=1; shift ;;
    --outputs-file)    OUTPUTS_FILE="${2:?missing value for $1}"; shift 2 ;;
    -h|--help)         usage; exit 0 ;;
    *)                 usage >&2; die "Unknown option: $1" ;;
  esac
done

if [ "$FROM_HOOK" = "1" ]; then
  # The interactive front end (make) handles routes itself after apply.
  [ "${FCKNAT_SKIP_ROUTES_HOOK:-0}" != "1" ] || exit 0
  DEPLOYMENT="${TG_CTX_TERRAGRUNT_DIR:-$DEPLOYMENT}"
  # A failure here must not look like a failed apply: the infrastructure is up.
  # shellcheck disable=SC2154 # rc is assigned inside the trap itself
  trap 'rc=$?; if [ $rc -ne 0 ]; then warn "Could not print route commands (exit $rc). Run: make routes D=${DEPLOYMENT#"$REPO_ROOT"/}"; fi; exit 0' EXIT
fi
DEPLOYMENT="$(cd "$DEPLOYMENT" 2>/dev/null && pwd)" || die "Deployment folder not found"

require aws jq
# Without a terminal there is nobody to ask: print the commands instead.
if [ "$ASK" = "1" ] && ! have_tty; then ASK=0; fi

OUTPUTS="$(load_outputs "$DEPLOYMENT" "$FROM_HOOK" "$OUTPUTS_FILE")" || die "Could not read outputs. Has this deployment been applied?"
REGION="$(out region)"
VPC_ID="$(out vpc_id)"
ENI_ID="$(out eni_id)"
PUBLIC_SUBNET="$(out public_subnet_id)"
EIP="$(out eip_public_ip)"
NAT_AZ="$(out availability_zone)"
[ -n "$ENI_ID" ] && [ -n "$VPC_ID" ] && [ -n "$REGION" ] || die "Outputs are missing. Has this deployment been applied?"

TABLE="$(classify_route_tables "$REGION" "$VPC_ID" "$ENI_ID" "$PUBLIC_SUBNET")"

# Validate any explicitly selected route tables.
if [ -n "$SELECTED" ]; then
  for rtb in $(printf '%s' "$SELECTED" | tr ',' ' '); do
    grep -qx "$rtb" <<<"$(cut -f1 <<<"$TABLE")" || die "$rtb is not a route table in $VPC_ID ($REGION)"
  done
fi
is_selected() { grep -q ",$1," <<<",$SELECTED,"; }

ADD_CMDS=""      # commands to run
CHANGES=""       # the same changes in plain words
CHANGE_COUNT=0
UNDO_CMDS=""     # commands that reverse them
SKIPPED=""       # human-readable notes
NOOP=""          # already correct
CROSS_AZ=""
OLD_NATS=""      # NAT gateways the switched tables use today
KEEP=""          # the old public IP to keep, if any

add_cmd()  { ADD_CMDS="${ADD_CMDS}# $1"$'\n'"$2"$'\n\n'; }
add_undo() { UNDO_CMDS="${UNDO_CMDS}# $1"$'\n'"$2"$'\n\n'; }
skip()     { SKIPPED="${SKIPPED}  - $1"$'\n'; }
change()   { CHANGES="${CHANGES}  - $1"$'\n'; CHANGE_COUNT=$((CHANGE_COUNT + 1)); }

while IFS=$'\t' read -r rtb cat tgt main subs azs name; do
  [ -n "$rtb" ] || continue
  label="$rtb ($name)"
  [ "$main" = "true" ] && label="$label [main]"
  if [ "$subs" = "-" ]; then subs=""; azs=""; label="$label no subnets"; else label="$label subnets: $subs"; fi

  if [ "$cat" = "self" ]; then
    if [ "$tgt" = "${tgt#igw-}" ]; then
      warn "fck-nat's own subnet ($PUBLIC_SUBNET, route table $rtb) does not send 0.0.0.0/0 to an internet gateway (it goes to '$tgt'). fck-nat must sit in a PUBLIC subnet or it cannot reach the internet."
    fi
    [ -z "$SELECTED" ] || ! is_selected "$rtb" || die "$rtb is fck-nat's own route table; pointing it at fck-nat would create a loop."
    continue
  fi

  if [ "$MODE" = "remove" ]; then
    if [ "$cat" = "done" ] && { [ -z "$SELECTED" ] || is_selected "$rtb"; }; then
      add_cmd "$label" "aws ec2 delete-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0"
      change "$label: remove the route to fck-nat (no internet access afterwards)"
      add_undo "$label" "aws ec2 create-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0 --network-interface-id $ENI_ID"
    fi
    continue
  fi

  if [ -n "$SELECTED" ]; then
    is_selected "$rtb" || continue
    [ "$cat" = "public" ] && die "$rtb sends 0.0.0.0/0 to an internet gateway (a public route table). Replacing it would cut off inbound internet access for: ${subs:-no subnets}. Refusing."
    if [ "$cat" = "other" ]; then cat="replace"; fi
  elif [ -z "$subs" ]; then
    skip "$rtb ($name): not used by any subnet"
    continue
  fi

  case "$cat" in
    done)
      NOOP="${NOOP}  - $label"$'\n' ;;
    create)
      add_cmd "$label" "aws ec2 create-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0 --network-interface-id $ENI_ID"
      change "$label: no internet route today -> fck-nat"
      add_undo "$label" "aws ec2 delete-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0" ;;
    replace)
      add_cmd "$label (currently -> $tgt)" "aws ec2 replace-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0 --network-interface-id $ENI_ID"
      change "$label: $tgt -> fck-nat"
      case "$tgt" in nat-*) OLD_NATS="${OLD_NATS} $tgt" ;; esac
      add_undo "$label (back to $tgt)" "aws ec2 replace-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0 $(target_flag "$tgt") $tgt" ;;
    blackhole)
      add_cmd "$label (currently -> $tgt, which no longer exists)" "aws ec2 replace-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0 --network-interface-id $ENI_ID"
      change "$label: broken route to $tgt -> fck-nat"
      add_undo "$label (was a blackhole route to $tgt, so the route is removed)" "aws ec2 delete-route --region $REGION --route-table-id $rtb --destination-cidr-block 0.0.0.0/0" ;;
    public)
      skip "$rtb ($name): public, 0.0.0.0/0 -> $tgt" ;;
    other)
      skip "$rtb ($name): 0.0.0.0/0 -> $tgt (not a NAT gateway; pass --route-tables $rtb to switch it)" ;;
  esac

  if [ "$cat" = "create" ] || [ "$cat" = "replace" ] || [ "$cat" = "blackhole" ]; then
    for az in $(printf '%s' "$azs" | tr ',' ' '); do
      [ "$az" = "$NAT_AZ" ] || CROSS_AZ="${CROSS_AZ} $az"
    done
  fi
done <<EOF
$TABLE
EOF

# ---- Report --------------------------------------------------------------
heading "fck-nat routing for $VPC_ID ($REGION)"
printf '  Static ENI (route target): %s\n' "$ENI_ID"
printf '  Public egress IP (EIP):    %s\n' "${EIP:-unknown}"
printf '  fck-nat availability zone: %s\n' "${NAT_AZ:-unknown}"

if [ -n "$NOOP" ]; then
  heading "Already routed through fck-nat"
  printf '%s' "$NOOP"
fi
if [ -n "$SKIPPED" ] && [ "$MODE" = "add" ]; then
  heading "Left alone"
  printf '%s' "$SKIPPED"
fi

if [ -z "$ADD_CMDS" ]; then
  if [ "$MODE" = "remove" ]; then
    heading "No route tables point at fck-nat. Nothing to remove."
  else
    heading "Nothing to do: no private route tables need a route to fck-nat."
    [ -n "$NOOP" ] || echo "  If a route table was skipped above, name it with --route-tables rtb-..."
  fi
  exit 0
fi

if [ "$ASK" = "1" ]; then
  if [ "$MODE" = "remove" ]; then
    heading "To take fck-nat out of the route tables"
  else
    heading "To send private subnets through fck-nat"
  fi
  printf '%s' "$CHANGES"
  echo "${C_DIM}  An undo script is saved before anything changes.${C_RESET}"
else
  if [ "$MODE" = "remove" ]; then
    heading "Commands to take fck-nat out of the route tables"
    echo "${C_DIM}# Private subnets lose internet access until you add another default route.${C_RESET}"
  else
    heading "Commands to send private subnets through fck-nat"
  fi
  printf '%s' "$ADD_CMDS"
  heading "To undo"
  printf '%s' "$UNDO_CMDS"
fi

if [ -n "$CROSS_AZ" ] && [ "$MODE" = "add" ]; then
  # shellcheck disable=SC2086 # AZ names never contain spaces
  other_azs="$(printf '%s\n' $CROSS_AZ | sort -u | paste -sd, - | sed 's/,/, /g')"
  echo "${C_DIM}Note: subnets in ${other_azs} use fck-nat in ${NAT_AZ} across AZs: \$0.01/GB each way, and they lose internet if ${NAT_AZ} has an outage.${C_RESET}"
  echo
fi

# The switch changes the address the outside world sees: say so beforehand.
if [ -n "$OLD_NATS" ]; then
  # shellcheck disable=SC2046,SC2086 # NAT gateway IDs never contain spaces
  old_ips="$(nat_public_ips "$REGION" $(printf '%s\n' $OLD_NATS | sort -u) 2>/dev/null)" || old_ips=""
  heading "Your outbound IP will change"
  if [ -n "$old_ips" ]; then
    while IFS=$'\t' read -r _ ip nat; do printf '  Now:    %s  (%s)\n' "$ip" "$nat"; done <<<"$old_ips"
  else
    echo "  Now:    could not be read from the NAT gateway"
  fi
  printf '  After:  %s  (fck-nat)\n' "${EIP:-unknown}"
  echo "  Anything that only accepts the old address will refuse traffic from the new one."
  if [ "$ASK" = "1" ] && [ "$APPLY" != "1" ]; then
    # With an Elastic IP of your own in deployment.hcl, that choice is made.
    if [ -n "$old_ips" ] && [ "$(out eip_managed_here)" != "false" ]; then
      echo
      KEEP="$(ask_keep_ip "$old_ips")" || { echo "Nothing changed. Run 'make' again whenever you are ready."; exit 0; }
      if [ "$KEEP" != "none" ]; then
        echo "  fck-nat can take over ${KEEP#* } once its NAT gateway is deleted. Until then traffic leaves"
        echo "  from $EIP: about 5 minutes if you test and delete straight away. Do it at a quiet time."
      fi
    fi
  else
    echo "  To keep it, see README.md#keeping-a-nat-gateways-ip"
  fi
  echo
fi

if [ "$ASK" = "1" ] && [ "$APPLY" != "1" ]; then
  plural="route table"; [ "$CHANGE_COUNT" = "1" ] || plural="route tables"
  if [ "$MODE" = "remove" ]; then
    question="Take fck-nat out of $CHANGE_COUNT $plural now?"
  else
    question="Switch $CHANGE_COUNT $plural to fck-nat now?"
  fi
  if confirm "$question"; then
    APPLY=1
    YES=1
  else
    echo "Nothing changed. Run 'make' again whenever you are ready."
    exit 0
  fi
fi

if [ "$APPLY" != "1" ]; then
  if [ "$MODE" = "remove" ]; then
    echo "Run these yourself, or: make routes-remove D=${DEPLOYMENT#"$REPO_ROOT"/}"
  else
    echo "Run these yourself, or: make routes-apply D=${DEPLOYMENT#"$REPO_ROOT"/}   then test with: make test D=${DEPLOYMENT#"$REPO_ROOT"/}"
  fi
  exit 0
fi

# ---- Apply ---------------------------------------------------------------
if [ "$YES" != "1" ]; then
  confirm "Run the commands above in $REGION?" || die "Cancelled. Nothing changed."
fi

[ -z "$KEEP" ] || save_keep_ip "$DEPLOYMENT" "$KEEP"
state_dir="$DEPLOYMENT/.fck-nat"
mkdir -p "$state_dir"
undo_file="$state_dir/undo-routes-$(date +%Y%m%d-%H%M%S).sh"
{
  echo "#!/usr/bin/env bash"
  if [ "$MODE" = "remove" ]; then
    echo "# Points $CHANGE_COUNT route table(s) at fck-nat again (they were taken off it on $(date -u '+%Y-%m-%d %H:%M UTC'))."
    echo "# fck-nat-undo: re-add"
  else
    echo "# Puts $CHANGE_COUNT route table(s) back as they were before fck-nat (switched on $(date -u '+%Y-%m-%d %H:%M UTC'))."
    echo "# fck-nat-undo: restore"
  fi
  echo "# VPC $VPC_ID ($REGION)"
  echo "# Runs every command even if one fails, then exits non-zero if any did."
  echo "set -uo pipefail"
  echo "failed=0"
  echo 'run() { "$@" --output text >/dev/null || { echo "FAILED: $*" >&2; failed=1; }; }'
  echo
  printf '%s' "$UNDO_CMDS" | sed 's/^aws /run aws /'
  # shellcheck disable=SC2016 # written literally into the undo script
  echo 'exit "$failed"'
} >"$undo_file"
chmod +x "$undo_file"
info "Undo script saved: ${undo_file#"$REPO_ROOT"/}"

failed=0
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  info "${line#aws ec2 }"
  # Commands are built above from AWS IDs only; word-splitting is intended.
  # shellcheck disable=SC2086
  if ! $line --output text >/dev/null; then
    failed=1
    warn "Command failed: $line"
  fi
done <<EOF
$ADD_CMDS
EOF

[ "$failed" = "0" ] || die "Some commands failed (see above). Undo with: $undo_file"
if [ "$MODE" = "remove" ]; then
  info "${C_GREEN}Done.${C_RESET}"
  exit 0
fi
info "${C_GREEN}Done.${C_RESET} Private subnets now use fck-nat."

# After an apply, offer the end-to-end test straight away.
if [ "$ASK" = "1" ] && [ "$FROM_HOOK" = "1" ]; then
  if confirm_yes "Test it now? (launches a t3.micro for ~3 minutes, under \$0.01)"; then
    outputs_tmp="$(mktemp)"
    printf '%s' "$OUTPUTS" >"$outputs_tmp"
    "$REPO_ROOT/scripts/test.sh" -d "$DEPLOYMENT" --outputs-file "$outputs_tmp" || true
    rm -f "$outputs_tmp"
  fi
  case "$KEEP" in
    eipalloc-*) warn "Traffic leaves from $EIP for now. To move ${KEEP#* } to fck-nat, run 'make', pick $(basename "$DEPLOYMENT") and choose 'Delete unused NAT gateways, or move their IP to fck-nat'." ;;
  esac
else
  [ "$ASK" = "1" ] || echo "Check egress with: make test D=${DEPLOYMENT#"$REPO_ROOT"/}"
fi
