#!/usr/bin/env bash
# Interactive front end for fck-nat. Run it with: make
#
# Sets up a deployment by picking the region, VPC and subnet from what is in
# the account, deploys it, switches the private route tables, tests it and
# offers to delete the NAT gateway it replaces. A menu manages existing
# deployments. There are no files to edit and no commands to copy.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DEPLOY_ROOT="$REPO_ROOT/deployments"
PLACEHOLDER_VPC="vpc-0123456789abcdef0"
export TG_BACKEND_BOOTSTRAP="${TG_BACKEND_BOOTSTRAP:-true}"
export TG_NO_TIPS="${TG_NO_TIPS:-true}"

have_tty || die "This is interactive and needs a terminal. For scripts and CI, use the individual targets in: make help"
require aws jq terragrunt

pause() {
  local _
  printf '\n%s' "${C_DIM}Press Enter to continue${C_RESET}" >/dev/tty
  read -r _ </dev/tty || true
}

# ---- AWS session -----------------------------------------------------------

aws_session() {
  local id
  while ! id="$(aws sts get-caller-identity --output json 2>/dev/null)"; do
    warn "No working AWS session${AWS_PROFILE:+ for profile $AWS_PROFILE}."
    if [ -n "$(aws configure get sso_session 2>/dev/null)$(aws configure get sso_start_url 2>/dev/null)" ]; then
      confirm_yes "Log in with 'aws sso login' now?" || exit 1
      aws sso login || die "SSO login failed."
    else
      die "Log in to AWS first (for example: aws sso login --profile <name>, then export AWS_PROFILE=<name>) and run 'make' again."
    fi
  done
  heading "AWS account $(jq -r .Account <<<"$id")"
  printf '  Signed in as %s\n' "$(jq -r .Arn <<<"$id")"
  confirm_yes "Use this account?" || die "Switch account (export AWS_PROFILE=<name>) and run 'make' again."
}

default_region() {
  local r="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  [ -n "$r" ] || r="$(aws configure get region 2>/dev/null || true)"
  printf '%s' "${r:-eu-west-2}"
}

# ---- Deployment folders ----------------------------------------------------

list_deployments() {
  local d
  for d in "$DEPLOY_ROOT"/*/; do
    [ -f "${d}deployment.hcl" ] || continue
    d="$(basename "$d")"
    [ "$d" = "example" ] || echo "$d"
  done
}

is_configured() {
  local v
  v="$(hcl_value "$DEPLOY_ROOT/$1/deployment.hcl" vpc_id)"
  [ -n "$v" ] && [ "$v" != "$PLACEHOLDER_VPC" ]
}

# set_hcl_value <file> <key> <value>: replaces an existing quoted setting.
set_hcl_value() {
  local tmp
  tmp="$(mktemp)"
  sed -E "s|^([[:space:]]*$2[[:space:]]*=[[:space:]]*)\"[^\"]*\"|\1\"$3\"|" "$1" >"$tmp"
  cat "$tmp" >"$1"
  rm -f "$tmp"
}

write_deployment() { # <name> <region> <vpc> <subnet> <az> <instance_type>
  local dir="$DEPLOY_ROOT/$1" f key
  f="$dir/deployment.hcl"
  mkdir -p "$dir"
  [ -f "$dir/terragrunt.hcl" ] || cp "$DEPLOY_ROOT/example/terragrunt.hcl" "$dir/terragrunt.hcl"

  # An existing file keeps its other settings; only these four change.
  if [ -f "$f" ]; then
    for key in aws_region vpc_id public_subnet_id instance_type; do
      [ -n "$(hcl_value "$f" "$key")" ] || { mv "$f" "$f.old"; warn "Saved the old settings file as $(rel "$f").old"; break; }
    done
  fi
  if [ -f "$f" ]; then
    set_hcl_value "$f" aws_region "$2"
    set_hcl_value "$f" vpc_id "$3"
    set_hcl_value "$f" public_subnet_id "$4"
    set_hcl_value "$f" instance_type "$6"
  else
    cat >"$f" <<EOF
# ---------------------------------------------------------------------------
# fck-nat deployment "$1", written by 'make' on $(date +%Y-%m-%d).
# Run 'make' to manage it. You can also edit this file by hand.
# ---------------------------------------------------------------------------
locals {
  aws_region = "$2"

  # The VPC served, and the PUBLIC subnet fck-nat runs in ($5).
  vpc_id           = "$3"
  public_subnet_id = "$4"

  instance_type = "$6"

  # ---- Optional settings (defaults shown) --------------------------------
  # existing_eip_allocation_id = "eipalloc-..." # keep an allow-listed IP
  # name                       = null           # default: fck-nat-<vpc>-<az>
  # ha_mode                    = true
  # ami_id                     = null           # null = latest fck-nat AMI
  # use_spot_instances         = false
  # use_cloudwatch_agent       = false          # ~\$17/month of custom metrics
  # attach_ssm_policy          = true
  # credit_specification       = null           # "standard" caps CPU cost
  # ebs_root_volume_size       = 8

  # Extra tags on every resource.
  tags = {}
}
EOF
  fi
  (cd "$dir" && terragrunt hcl fmt >/dev/null 2>&1) || true
}

rel() { printf '%s' "${1#"$REPO_ROOT"/}"; }

# ---- Reading a deployed stack ----------------------------------------------

# load_deployment <name>: sets DIR, OUTPUTS, OUT_FILE, REGION, VPC_ID, ENI_ID,
# PUBLIC_SUBNET, EIP. Returns 1 if the stack has not been deployed.
load_deployment() { # <name> [quiet]
  DIR="$DEPLOY_ROOT/$1"
  info "Reading $1's state"
  OUTPUTS="$(load_outputs "$DIR")" || OUTPUTS="{}"
  REGION="$(out region)"
  VPC_ID="$(out vpc_id)"
  ENI_ID="$(out eni_id)"
  PUBLIC_SUBNET="$(out public_subnet_id)"
  EIP="$(out eip_public_ip)"
  if [ -z "$ENI_ID" ]; then
    [ "${2:-}" = "quiet" ] || warn "$1 is not deployed yet. Choose 'Deploy or update' first."
    return 1
  fi
  mkdir -p "$DIR/.fck-nat"
  OUT_FILE="$DIR/.fck-nat/outputs.json"
  printf '%s' "$OUTPUTS" >"$OUT_FILE"
}

routed_count() {
  classify_route_tables "$REGION" "$VPC_ID" "$ENI_ID" "$PUBLIC_SUBNET" | awk -F'\t' '$2 == "done"' | wc -l | tr -d ' '
}

# ---- Set up ----------------------------------------------------------------

setup_flow() {
  local preset="${1:-}" region vpcs subnets rts nats info_json vpc_lines line
  local labels=() ids=() def i vpc vpc_name pub_lines subnet az nat_az best_az type name existing other_az
  heading "Set up fck-nat${preset:+ for $preset}"

  region="$(ask "AWS region" "$(default_region)")"
  info "Looking at the VPCs in $region"
  vpcs="$(aws ec2 describe-vpcs --region "$region" --output json)" || { warn "Could not list VPCs in $region."; return 0; }
  subnets="$(aws ec2 describe-subnets --region "$region" --output json)"
  rts="$(aws ec2 describe-route-tables --region "$region" --output json)"
  nats="$(aws ec2 describe-nat-gateways --region "$region" --filter "Name=state,Values=available,pending" --output json)"

  # One object per subnet: its VPC, AZ, where 0.0.0.0/0 goes, public or not.
  info_json="$(jq -n --argjson rts "$rts" --argjson subnets "$subnets" '
    def name_of: ((.Tags // []) | map(select(.Key == "Name") | .Value | gsub("[[:cntrl:]]"; "?")) | first) // "-";
    $rts.RouteTables as $all
    | [ $subnets.Subnets[] as $s
        | ([$all[] | select(any(.Associations[]?; .SubnetId == $s.SubnetId))] | first) as $explicit
        | ($explicit // ([$all[] | select(.VpcId == $s.VpcId and any(.Associations[]?; .Main == true))] | first)) as $rt
        | (first($rt.Routes[]? | select(.DestinationCidrBlock == "0.0.0.0/0")) // null) as $d
        | (if $d == null then "none" else ($d.NatGatewayId // $d.GatewayId // $d.TransitGatewayId
            // $d.NetworkInterfaceId // $d.InstanceId // $d.VpcPeeringConnectionId // "other") end) as $t
        | { id: $s.SubnetId, vpc: $s.VpcId, az: $s.AvailabilityZone, cidr: ($s.CidrBlock // "-"),
            name: ($s | name_of), target: $t, public: ($t | startswith("igw-")) } ]')"

  vpc_lines="$(jq -r -n --argjson vpcs "$vpcs" --argjson info "$info_json" --argjson nats "$nats" '
    def name_of: ((.Tags // []) | map(select(.Key == "Name") | .Value | gsub("[[:cntrl:]]"; "?")) | first) // "-";
    $vpcs.Vpcs[] | . as $v
    | [$info[] | select(.vpc == $v.VpcId)] as $ss
    | [ $v.VpcId, $v.CidrBlock, ($v | name_of),
        ($ss | map(select(.public | not)) | length),
        ([$nats.NatGateways[] | select(.VpcId == $v.VpcId)] | length),
        ($v.IsDefault | tostring) ] | @tsv')"
  [ -n "$vpc_lines" ] || { warn "There are no VPCs in $region."; return 0; }

  def=""
  i=1
  while IFS=$'\t' read -r vpc cidr vname nprivate nnat isdef; do
    ids+=("$vpc")
    line="$vpc  $cidr  $vname  - $nprivate private subnet(s), $nnat NAT gateway(s)"
    [ "$isdef" = "true" ] && line="$line [default VPC]"
    labels+=("$line")
    if [ -z "$def" ] && [ "$nnat" -gt 0 ]; then def="$i"; fi
    i=$((i + 1))
  done <<<"$vpc_lines"
  [ -n "$def" ] || def=1
  i="$(choose "Which VPC should fck-nat serve?" "$def" "${labels[@]}")" || return 0
  vpc="${ids[$((i - 1))]}"
  vpc_name="$(printf '%s\n' "$vpc_lines" | awk -F'\t' -v v="$vpc" '$1 == v { print $3 }')"

  # What the private subnets use today.
  heading "Private subnets in $vpc"
  jq -r --arg v "$vpc" '
    [.[] | select(.vpc == $v and (.public | not))]
    | if length == 0 then "  none"
      else group_by(.target)[] | "  \(length) subnet(s) in \([.[].az] | unique | join(", ")) -> \(.[0].target | if . == "none" then "no internet route" else . end)"
      end' <<<"$info_json"

  # Public subnets to put fck-nat in. Recommend the AZ of an existing NAT
  # gateway (what the subnets use today), else the AZ with most private subnets.
  pub_lines="$(jq -r --arg v "$vpc" '[.[] | select(.vpc == $v and .public)] | sort_by(.az)[] | [.id, .az, .cidr, .name] | @tsv' <<<"$info_json")"
  if [ -z "$pub_lines" ]; then
    warn "$vpc has no public subnet (one whose route table sends 0.0.0.0/0 to an internet gateway). fck-nat needs one to reach the internet."
    return 0
  fi
  nat_az="$(jq -r --arg v "$vpc" --argjson info "$info_json" '
    [.NatGateways[] | select(.VpcId == $v) | .SubnetId as $s | $info[] | select(.id == $s) | .az] | first // empty' <<<"$nats")"
  best_az="$(jq -r --arg v "$vpc" '[.[] | select(.vpc == $v and (.public | not)) | .az] | group_by(.) | max_by(length) | .[0] // empty' <<<"$info_json")"
  best_az="${nat_az:-$best_az}"

  labels=(); ids=(); def=""; i=1
  while IFS=$'\t' read -r subnet az cidr sname; do
    ids+=("$subnet|$az")
    line="$subnet  $az  $cidr  $sname"
    if [ -z "$def" ] && [ "$az" = "$best_az" ]; then
      def="$i"
      if [ -n "$nat_az" ]; then line="$line  (same AZ as your NAT gateway)"; else line="$line  (AZ with the most private subnets)"; fi
    fi
    labels+=("$line")
    i=$((i + 1))
  done <<<"$pub_lines"
  [ -n "$def" ] || def=1
  i="$(choose "Which public subnet should fck-nat run in?" "$def" "${labels[@]}")" || return 0
  subnet="${ids[$((i - 1))]%%|*}"
  az="${ids[$((i - 1))]##*|}"

  i="$(choose "How big?" 2 \
    "t4g.nano     Arm, ~32 Mbps sustained,  ~\$3/month   (cheapest)" \
    "t3.micro     x86, ~64 Mbps sustained,  ~\$7.60/month" \
    "c6gn.medium  Arm, ~1.6 Gbps sustained, ~\$32/month  (heavy traffic)" \
    "c7gn.medium  Arm, ~3.1 Gbps sustained, ~\$46/month  (heavier traffic)")" || return 0
  case "$i" in 1) type=t4g.nano ;; 2) type=t3.micro ;; 3) type=c6gn.medium ;; *) type=c7gn.medium ;; esac

  # Folder name for this deployment.
  if [ -n "$preset" ]; then
    name="$preset"
  else
    name="$(printf '%s' "${vpc_name#-}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
    [ -n "$name" ] || name="$vpc"
    name="$name-${az: -1}"
    while :; do
      name="$(ask "Name for this deployment" "$name")"
      case "$name" in
        example|''|-*|*[!a-z0-9-]*) printf 'Use lower-case letters, digits and dashes (not "example").\n' >/dev/tty; continue ;;
      esac
      if [ -d "$DEPLOY_ROOT/$name" ] && is_configured "$name"; then
        printf '%s already exists. Pick another name, or manage it from the main menu.\n' "deployments/$name" >/dev/tty
        continue
      fi
      break
    done
  fi

  # A second fck-nat in the same VPC only makes sense in another AZ.
  for existing in $(list_deployments); do
    [ "$existing" != "$name" ] || continue
    [ "$(hcl_value "$DEPLOY_ROOT/$existing/deployment.hcl" vpc_id)" = "$vpc" ] || continue
    other_az="$(jq -r --arg s "$(hcl_value "$DEPLOY_ROOT/$existing/deployment.hcl" public_subnet_id)" \
      '[.[] | select(.id == $s) | .az] | first // empty' <<<"$info_json")"
    if [ "$other_az" = "$az" ]; then
      warn "deployments/$existing already runs fck-nat for $vpc in $az. Two in the same AZ add cost and nothing else."
      confirm "Carry on anyway?" || return 0
    else
      info "deployments/$existing serves $vpc from ${other_az:-another AZ}; this adds one in $az (one per AZ, see docs/operations.md#multi-az)."
    fi
  done

  write_deployment "$name" "$region" "$vpc" "$subnet" "$az" "$type"
  heading "Saved deployments/$name"
  printf '  Region:  %s\n  VPC:     %s %s\n  Subnet:  %s (%s, public)\n  Size:    %s\n' \
    "$region" "$vpc" "${vpc_name#-}" "$subnet" "$az" "$type"
  if confirm_yes "Deploy it now?"; then
    deploy "$name"
  else
    echo "Run 'make' when you are ready and pick $name."
  fi
}

# ---- Actions on a deployment -----------------------------------------------

deploy() {
  local name="$1"
  heading "Deploying $name"
  echo "OpenTofu lists what it will create or change, then asks you to type 'yes'."
  echo
  while ! (cd "$DEPLOY_ROOT/$name" && FCKNAT_SKIP_ROUTES_HOOK=1 terragrunt apply); do
    warn "The deploy did not finish (see above)."
    printf '%s\n' \
      "  'Authentication Failure' or 'capacity satisfied' on the Auto Scaling group on a first" \
      "  deploy usually means AWS had not finished setting up a new IAM role (Auto Scaling's" \
      "  own, or fck-nat's) when the instance launched. Trying again a little later fixes it" \
      "  (the group is recreated)."
    confirm_yes "Wait 30 seconds and try again?" || return 0
    sleep 30
  done
  load_deployment "$name" || return 0
  info "${C_GREEN}fck-nat is deployed.${C_RESET} Public IP for all outbound traffic: ${EIP}"
  routes_flow "$name" || return 0
  [ "$(routed_count)" -gt 0 ] || return 0
  if confirm_yes "Test it now? (launches a t3.micro for ~3 minutes, under \$0.01)"; then
    "$REPO_ROOT/scripts/test.sh" -d "$DIR" --outputs-file "$OUT_FILE" || return 0
    nat_cleanup "$name"
  fi
}

routes_flow() {
  [ -n "${OUT_FILE:-}" ] && [ "$DIR" = "$DEPLOY_ROOT/$1" ] || load_deployment "$1" || return 1
  "$REPO_ROOT/scripts/routes.sh" -d "$DIR" --outputs-file "$OUT_FILE" --ask || return 1
}

test_flow() {
  load_deployment "$1" || return 0
  "$REPO_ROOT/scripts/test.sh" -d "$DIR" --outputs-file "$OUT_FILE" || return 0
  nat_cleanup "$1"
}

# Offers to delete NAT gateways in the VPC that no route table uses any more.
nat_cleanup() {
  local rts nats unused nat subnet ip alloc found=0
  [ -n "${OUT_FILE:-}" ] && [ "$DIR" = "$DEPLOY_ROOT/$1" ] || load_deployment "$1" || return 0
  rts="$(aws ec2 describe-route-tables --region "$REGION" --filters "Name=vpc-id,Values=$VPC_ID" --output json)"
  nats="$(aws ec2 describe-nat-gateways --region "$REGION" --filter "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" --output json)"
  unused="$(jq -r --argjson rts "$rts" '
    [$rts.RouteTables[].Routes[]? | .NatGatewayId // empty] as $used
    | .NatGateways[] | select(.NatGatewayId as $n | $used | index($n) | not)
    | [.NatGatewayId, .SubnetId, (.NatGatewayAddresses[0].PublicIp // "-"), (.NatGatewayAddresses[0].AllocationId // "-")] | @tsv' <<<"$nats")"
  while IFS=$'\t' read -r nat subnet ip alloc; do
    [ -n "$nat" ] || continue
    found=1
    heading "NAT gateway $nat is no longer used"
    printf '  No route table points at it. It still costs ~%s/month plus %s/GB.\n' "\$33" "\$0.045"
    printf '  Deleting it means route roll-back scripts that point back at it stop working.\n'
    confirm "Delete $nat now?" || continue
    aws ec2 delete-nat-gateway --region "$REGION" --nat-gateway-id "$nat" --output text >/dev/null
    info "Deleting $nat (takes about a minute)"
    if [ "$alloc" != "-" ]; then
      printf '  Its Elastic IP %s stays allocated afterwards (~%s/month).\n' "$ip" "\$3.65"
      printf '  Release it only if nothing (partners, firewalls) allow-lists %s.\n' "$ip"
      if confirm "Release $ip once $nat has gone?"; then
        if aws ec2 wait nat-gateway-deleted --region "$REGION" --nat-gateway-ids "$nat" \
          && aws ec2 release-address --region "$REGION" --allocation-id "$alloc"; then
          info "Released $ip"
        else
          warn "Could not release $ip ($alloc). Release it in the EC2 console under Elastic IPs."
        fi
      fi
    fi
  done <<<"$unused"
  [ "$found" = "1" ] || info "No unused NAT gateways in $VPC_ID."
}

# Runs a saved undo script (newest first).
# undo_kind <file>: "restore" (back to before fck-nat) or "re-add" (back onto
# fck-nat). Older scripts have no marker: a re-add script only creates routes
# to a network interface.
undo_kind() {
  local kind
  kind="$(sed -n 's/^# fck-nat-undo: //p' "$1" | head -n 1)"
  if [ -z "$kind" ]; then
    if grep -qv 'create-route.*--network-interface-id' <<<"$(grep -E '^(run )?aws' "$1")"; then kind=restore; else kind=re-add; fi
  fi
  printf '%s' "$kind"
}

has_undo() { # <name> <kind>
  local f
  for f in "$DEPLOY_ROOT/$1/.fck-nat"/undo-routes-*.sh; do
    [ -f "$f" ] && [ "$(undo_kind "$f")" = "$2" ] && return 0
  done
  return 1
}

rollback_flow() { # <name> [restore]: only offer scripts of that kind
  local dir="$DEPLOY_ROOT/$1/.fck-nat" only="${2:-}" files=() labels=() f i
  # Names carry a timestamp, so the glob is oldest first: walk it backwards.
  for f in "$dir"/undo-routes-*.sh; do
    [ -f "$f" ] || continue
    [ -z "$only" ] || [ "$(undo_kind "$f")" = "$only" ] || continue
    files=("$f" ${files[@]+"${files[@]}"})
    labels=("$(sed -n '2s/^# //p' "$f")" ${labels[@]+"${labels[@]}"})
  done
  if [ "${#files[@]}" -eq 0 ]; then
    if [ -n "$only" ]; then
      warn "There is no saved roll-back for switching $1's route tables to fck-nat (it was made elsewhere, or already used)."
    else
      info "No route changes to roll back for $1."
    fi
    return 1
  fi
  i="$(choose "Which change should be undone? (newest first)" 1 "${labels[@]}")" || return 0
  f="${files[$((i - 1))]}"
  heading "This will run"
  grep -E '^(run )?aws' "$f" | sed -E 's/^(run )?/  /'
  confirm "Run it?" || return 0
  if bash "$f"; then
    mv "$f" "$f.done"
    info "${C_GREEN}Rolled back.${C_RESET}"
  else
    warn "Some commands failed (see above), usually because the NAT gateway it points back to has been deleted."
    return 1
  fi
}

resize_flow() {
  local name="$1" f="$DEPLOY_ROOT/$1/deployment.hcl" i type
  i="$(choose "New size (now: $(hcl_value "$f" instance_type))" "" \
    "t4g.nano     Arm, ~32 Mbps sustained,  ~\$3/month" \
    "t3.micro     x86, ~64 Mbps sustained,  ~\$7.60/month" \
    "c6gn.medium  Arm, ~1.6 Gbps sustained, ~\$32/month" \
    "c7gn.medium  Arm, ~3.1 Gbps sustained, ~\$46/month")" || return 0
  case "$i" in 1) type=t4g.nano ;; 2) type=t3.micro ;; 3) type=c6gn.medium ;; *) type=c7gn.medium ;; esac
  set_hcl_value "$f" instance_type "$type"
  heading "Applying the new size"
  (cd "$DEPLOY_ROOT/$name" && FCKNAT_SKIP_ROUTES_HOOK=1 terragrunt apply) || { warn "The apply did not finish (see above)."; return 0; }
  load_deployment "$name" || return 0
  echo "The running instance keeps its old size until it is replaced."
  if confirm "Replace it now? Private subnets lose internet access for a few minutes."; then
    if aws autoscaling start-instance-refresh --region "$REGION" --auto-scaling-group-name "$(out name)" \
      --preferences MinHealthyPercentage=0 --output text >/dev/null; then
      info "Replacing the instance. Choose 'Test' in a few minutes to check it."
    else
      warn "Could not start the instance refresh."
    fi
  fi
}

destroy_flow() {
  local name="$1" n i
  heading "Destroy fck-nat in $name"

  # 1. Nothing may still route through fck-nat, or those subnets are cut off.
  if load_deployment "$name" quiet; then
    n="$(routed_count)"
    while [ "$n" -gt 0 ]; do
      if has_undo "$name" restore; then
        i="$(choose "$n route table(s) still send internet traffic to fck-nat. Destroying it now would cut those subnets off the internet." 1 \
          "Put them back as they were before fck-nat (roll back)" \
          "Remove the routes anyway (those subnets lose internet access)" \
          "Cancel")" || return 0
      else
        warn "There is no saved roll-back for these route tables. To keep their internet access, give them another default route first (for example a NAT gateway)."
        i="$(choose "$n route table(s) still send internet traffic to fck-nat. Destroying it now would cut those subnets off the internet." 2 \
          "Remove the routes anyway (those subnets lose internet access)" \
          "Cancel")" || return 0
        i=$((i + 1)) # same numbering as the menu above
      fi
      case "$i" in
        1) rollback_flow "$name" restore || true ;;
        2) "$REPO_ROOT/scripts/routes.sh" -d "$DIR" --outputs-file "$OUT_FILE" --remove --apply --yes || true ;;
        *) return 0 ;;
      esac
      n="$(routed_count)"
      [ "$n" = "0" ] || warn "$n route table(s) still point at fck-nat."
    done
    info "No route table points at fck-nat."
    printf '  It will delete the fck-nat instance, its Auto Scaling group, launch template, network
'
    printf '  interface, security group and IAM role, '
    if [ "$(out eip_managed_here)" = "false" ]; then
      printf 'and keep your own Elastic IP %s.
' "$EIP"
    else
      printf 'and release its Elastic IP %s.
' "$EIP"
    fi
  else
    echo "  No complete deployment found (it may have failed part-way). Anything it did create is deleted."
  fi

  # 2. Destroy.
  echo "  OpenTofu lists everything it will delete, then asks you to type 'yes'."
  echo
  if ! (cd "$DEPLOY_ROOT/$name" && terragrunt destroy); then
    warn "The destroy did not finish (see above). Choose 'Destroy fck-nat' again to retry; it carries on from where it stopped."
    return 0
  fi
  rm -f "$DEPLOY_ROOT/$name/.fck-nat/outputs.json"
  info "${C_GREEN}fck-nat in $name is destroyed.${C_RESET} The shared state bucket is kept for other deployments."

  # 3. The folder holds the settings (to deploy again) and the roll-back scripts.
  if confirm "Also delete the deployments/$name folder (settings and roll-back scripts)?"; then
    rm -rf "${DEPLOY_ROOT:?}/$name"
    info "Deleted deployments/$name"
  fi
}

manage_menu() {
  local name="$1" f i
  f="$DEPLOY_ROOT/$name/deployment.hcl"
  while [ -f "$f" ]; do
    OUT_FILE=""
    heading "$name: $(hcl_value "$f" vpc_id) in $(hcl_value "$f" aws_region), $(hcl_value "$f" instance_type)"
    i="$(choose "What would you like to do?" "" \
      "Deploy or update" \
      "Check routes / switch private subnets to fck-nat" \
      "Test internet access through fck-nat" \
      "Delete NAT gateways that are no longer used" \
      "Roll back a route change" \
      "Change the instance size" \
      "Destroy fck-nat" \
      "Back")" || return 0
    case "$i" in
      1) deploy "$name" ;;
      2) routes_flow "$name" || true ;;
      3) test_flow "$name" ;;
      4) nat_cleanup "$name" ;;
      5) rollback_flow "$name" ;;
      6) resize_flow "$name" ;;
      7) destroy_flow "$name" ;;
      *) return 0 ;;
    esac
    pause
  done
}

main_menu() {
  local names=() labels=() name i
  while :; do
    names=(); labels=("Set up fck-nat for a VPC")
    for name in $(list_deployments); do
      names+=("$name")
      if is_configured "$name"; then
        labels+=("Manage $name ($(hcl_value "$DEPLOY_ROOT/$name/deployment.hcl" vpc_id), $(hcl_value "$DEPLOY_ROOT/$name/deployment.hcl" aws_region))")
      else
        labels+=("Finish setting up $name (no VPC chosen yet)")
      fi
    done
    labels+=("Quit")
    if [ "${#names[@]}" -eq 0 ]; then
      setup_flow ""
      [ -n "$(list_deployments)" ] || exit 0
      continue
    fi
    i="$(choose "What would you like to do? (q quits)" "" "${labels[@]}")" || exit 0
    if [ "$i" = "1" ]; then
      setup_flow ""
    elif [ "$i" = "${#labels[@]}" ]; then
      exit 0
    else
      name="${names[$((i - 2))]}"
      if is_configured "$name"; then manage_menu "$name"; else setup_flow "$name"; fi
    fi
  done
}

printf '%s\n' "${C_BOLD}fck-nat${C_RESET}: a cheap replacement for NAT gateways. Ctrl-C or q quits at any time."
case "${1:-}" in
  "")
    aws_session
    main_menu ;;
  destroy) # make destroy D=deployments/<name>
    target="$(basename "${2:?usage: fck-nat.sh destroy <deployment folder>}")"
    [ -f "$DEPLOY_ROOT/$target/deployment.hcl" ] || die "No deployment at deployments/$target"
    aws_session
    destroy_flow "$target" ;;
  *) die "Usage: scripts/fck-nat.sh [destroy <deployment folder>]" ;;
esac
