#!/usr/bin/env bash
# End-to-end test: checks fck-nat is healthy, then launches a throwaway
# instance (no public IP) in a private subnet routed through fck-nat, reads
# the public IP it sees on the internet from its console output, and checks
# it equals the fck-nat Elastic IP. Everything it creates is removed on exit.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

usage() {
  cat <<EOF
Usage: scripts/test.sh [options]

  -d, --deployment DIR    Deployment folder (default: deployments/example)
  -s, --subnet ID         Private subnet to test from (default: the first
                          subnet whose route table already points at fck-nat,
                          preferring fck-nat's own AZ)
      --instance-type T   Test instance type, x86 (default: t3.micro)
      --wait SECONDS      How long to wait for a freshly started fck-nat
                          to attach its ENI and Elastic IP (default: 240)
      --keep              Do not terminate the test instance (debugging);
                          it still terminates itself after 20 minutes
      --outputs-file FILE Read 'terraform output -json' from FILE (testing)
  -h, --help              Show this help.

Cost: one t3.micro for about 3 minutes (well under \$0.01).
Needs: ec2:RunInstances, TerminateInstances, CreateSecurityGroup,
DeleteSecurityGroup, CreateTags, GetConsoleOutput, Describe*, and
ssm:GetParameter (for the Amazon Linux AMI ID).
EOF
}

DEPLOYMENT="$DEFAULT_DEPLOYMENT"
SUBNET=""
TEST_TYPE="t3.micro"
KEEP=0
OUTPUTS_FILE=""
TIMEOUT_SECONDS=480
BOOT_WAIT=240

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--deployment)  DEPLOYMENT="${2:?missing value for $1}"; shift 2 ;;
    -s|--subnet)      SUBNET="${2:?missing value for $1}"; shift 2 ;;
    --instance-type)  TEST_TYPE="${2:?missing value for $1}"; shift 2 ;;
    --wait)           BOOT_WAIT="${2:?missing value for $1}"; shift 2 ;;
    --keep)           KEEP=1; shift ;;
    --outputs-file)   OUTPUTS_FILE="${2:?missing value for $1}"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *)                usage >&2; die "Unknown option: $1" ;;
  esac
done
DEPLOYMENT="$(cd "$DEPLOYMENT" 2>/dev/null && pwd)" || die "Deployment folder not found"

require aws jq

OUTPUTS="$(load_outputs "$DEPLOYMENT" 0 "$OUTPUTS_FILE")" || die "Could not read outputs. Has this deployment been applied?"
REGION="$(out region)"
VPC_ID="$(out vpc_id)"
ENI_ID="$(out eni_id)"
PUBLIC_SUBNET="$(out public_subnet_id)"
EIP="$(out eip_public_ip)"
EIP_ALLOC="$(out eip_allocation_id)"
NAT_AZ="$(out availability_zone)"
[ -n "$ENI_ID" ] && [ -n "$EIP" ] || die "Outputs are missing. Has this deployment been applied?"

PASS="${C_GREEN}PASS${C_RESET}"
FAIL="${C_RED}FAIL${C_RESET}"
problems=0
# ok <test...>: prints 0 if the test passes, else 1 (safe under set -e).
ok() { if "$@"; then echo 0; else echo 1; fi; }
check() { # check <0 pass | 1 fail> <message>
  if [ "$1" = "0" ]; then printf '  [%s] %s\n' "$PASS" "$2"; else printf '  [%s] %s\n' "$FAIL" "$2"; problems=$((problems + 1)); fi
}

# ---- 1. fck-nat health -----------------------------------------------------
heading "1/3  fck-nat health ($VPC_ID, $REGION)"

# A new instance needs 1-2 minutes to boot and attach the ENI and Elastic IP.
boot_deadline=$(( $(date +%s) + BOOT_WAIT ))
waited=0
while :; do
  eni_json="$(aws ec2 describe-network-interfaces --region "$REGION" --network-interface-ids "$ENI_ID" --output json)"
  nat_instance="$(printf '%s' "$eni_json" | jq -r '.NetworkInterfaces[0].Attachment.InstanceId // empty')"
  eip_json="$(aws ec2 describe-addresses --region "$REGION" --allocation-ids "$EIP_ALLOC" --output json)"
  eip_instance="$(printf '%s' "$eip_json" | jq -r '.Addresses[0].InstanceId // empty')"
  if [ -n "$nat_instance" ] && [ "$eip_instance" = "$nat_instance" ]; then break; fi
  [ "$(date +%s)" -lt "$boot_deadline" ] || break
  [ "$waited" = "1" ] || printf '%s' "${C_DIM}  Waiting for fck-nat to finish starting (up to ${BOOT_WAIT}s)${C_RESET}" >&2
  waited=1
  printf '.' >&2
  sleep 10
done
[ "$waited" = "0" ] || echo >&2
eni_status="$(printf '%s' "$eni_json" | jq -r '.NetworkInterfaces[0].Status')"
sdc="$(printf '%s' "$eni_json" | jq -r '.NetworkInterfaces[0].SourceDestCheck')"
check "$(ok [ -n "$nat_instance" ])" "Static ENI $ENI_ID is attached to an instance (${nat_instance:-none}, status $eni_status)"
check "$(ok [ "$sdc" = "false" ])" "Source/destination check is off on $ENI_ID"

if [ -n "$nat_instance" ]; then
  inst_state="$(aws ec2 describe-instances --region "$REGION" --instance-ids "$nat_instance" \
    --query 'Reservations[0].Instances[0].State.Name' --output text)"
  check "$(ok [ "$inst_state" = "running" ])" "fck-nat instance $nat_instance is running ($inst_state)"
fi

check "$(ok [ -n "$eip_instance" -a "$eip_instance" = "$nat_instance" ])" "Elastic IP $EIP is associated with the fck-nat instance (${eip_instance:-not associated})"

if [ "$problems" -gt 0 ]; then
  echo
  warn "fck-nat is not healthy yet. A new instance takes 1-2 minutes to boot and attach the ENI and EIP; wait and re-run. See docs/operations.md#troubleshooting."
  exit 1
fi

# ---- 2. pick a private subnet --------------------------------------------
heading "2/3  Choosing a private subnet routed through fck-nat"
TABLE="$(classify_route_tables "$REGION" "$VPC_ID" "$ENI_ID" "$PUBLIC_SUBNET")"
routed="$(printf '%s\n' "$TABLE" | awk -F'\t' '$2 == "done" && $5 != "-" { print $5 }' | tr ',' '\n' | sed '/^$/d')"

if [ -z "$routed" ]; then
  die "No private subnet uses fck-nat yet. Run 'make' and choose to switch the routes first."
fi

if [ -n "$SUBNET" ]; then
  grep -qx "$SUBNET" <<<"$routed" \
    || die "$SUBNET's route table does not send 0.0.0.0/0 to fck-nat ($ENI_ID). Routed subnets: $(printf '%s' "$routed" | tr '\n' ' ')"
else
  # shellcheck disable=SC2046 # subnet IDs never contain spaces
  subnets_json="$(aws ec2 describe-subnets --region "$REGION" --subnet-ids $(printf '%s' "$routed" | tr '\n' ' ') --output json)"
  SUBNET="$(printf '%s' "$subnets_json" | jq -r --arg az "$NAT_AZ" --arg routed "$(printf '%s' "$routed" | tr '\n' ' ')" '
    ($routed | split(" ")) as $ok
    | [.Subnets[] | select(.SubnetId as $id | $ok | index($id))]
    | ([.[] | select(.AvailabilityZone == $az)] + .) | first | .SubnetId')"
fi
info "Using $SUBNET (routed through $ENI_ID)"

# ---- 3. launch a throwaway instance --------------------------------------
heading "3/3  Launching a throwaway test instance (no public IP)"
stamp="$(date +%Y%m%d%H%M%S)"
INSTANCE_ID=""
SG_ID=""

cleanup() {
  local rc=$?
  set +e
  if [ -n "$INSTANCE_ID" ]; then
    if [ "$KEEP" = "1" ]; then
      info "Leaving $INSTANCE_ID running (--keep). It terminates itself within 20 minutes."
    else
      info "Terminating $INSTANCE_ID"
      aws ec2 terminate-instances --region "$REGION" --instance-ids "$INSTANCE_ID" --output text >/dev/null
      aws ec2 wait instance-terminated --region "$REGION" --instance-ids "$INSTANCE_ID"
    fi
  fi
  if [ -n "$SG_ID" ] && [ "$KEEP" != "1" ]; then
    info "Deleting security group $SG_ID"
    aws ec2 delete-security-group --region "$REGION" --group-id "$SG_ID" >/dev/null \
      || warn "Could not delete $SG_ID; delete it by hand once the instance has gone."
  elif [ -n "$SG_ID" ]; then
    warn "Delete security group $SG_ID by hand once $INSTANCE_ID has terminated."
  fi
  exit $rc
}
trap cleanup EXIT
trap 'exit 130' INT TERM

AMI_ID="$(aws ssm get-parameter --region "$REGION" \
  --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query Parameter.Value --output text)"

SG_ID="$(aws ec2 create-security-group --region "$REGION" --vpc-id "$VPC_ID" \
  --group-name "fck-nat-test-$stamp" \
  --description "Temporary: fck-nat egress test (outbound only)" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=fck-nat-test-$stamp},{Key=Project,Value=fck-nat}]" \
  --query GroupId --output text)"
info "Created security group $SG_ID (no inbound rules)"

userdata="$(mktemp)"
cat >"$userdata" <<'USERDATA'
#!/bin/bash
# Safety net: this instance terminates itself after 20 minutes no matter what.
shutdown -h +20 >/dev/null 2>&1
say() { echo "FCKNAT-TEST-$*"; echo "FCKNAT-TEST-$*" >/dev/console 2>/dev/null || true; }
ip=""
for _ in $(seq 1 24); do
  ip="$(curl -s --max-time 5 https://checkip.amazonaws.com | tr -d '[:space:]')"
  [ -n "$ip" ] && break
  sleep 5
done
say "IP: ${ip:-NONE}"
say "HTTPS: $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://aws.amazon.com/ || echo 000)"
say "DNS: $(getent hosts example.com >/dev/null && echo ok || echo failed)"
say "END"
USERDATA

INSTANCE_ID="$(aws ec2 run-instances --region "$REGION" \
  --image-id "$AMI_ID" --instance-type "$TEST_TYPE" --count 1 \
  --subnet-id "$SUBNET" --security-group-ids "$SG_ID" --no-associate-public-ip-address \
  --instance-initiated-shutdown-behavior terminate \
  --metadata-options HttpTokens=required \
  --user-data "file://$userdata" \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=fck-nat-test-$stamp},{Key=Project,Value=fck-nat}]" \
  --query 'Instances[0].InstanceId' --output text)"
rm -f "$userdata"
info "Launched $INSTANCE_ID ($TEST_TYPE) in $SUBNET; waiting for its result (usually 1-3 minutes)"

result=""
deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  console="$(aws ec2 get-console-output --region "$REGION" --instance-id "$INSTANCE_ID" --latest \
    --query Output --output text 2>/dev/null || true)"
  if grep -q 'FCKNAT-TEST-END' <<<"$console"; then
    result="$console"
    break
  fi
  printf '.' >&2
  sleep 10
done
echo >&2

[ -n "$result" ] || die "Timed out after ${TIMEOUT_SECONDS}s waiting for the test instance. Re-run with --keep and inspect: aws ec2 get-console-output --region $REGION --instance-id $INSTANCE_ID --latest --output text"

# Value after the first "FCKNAT-TEST-<key>: " marker in the console output.
field() {
  awk -v k="FCKNAT-TEST-$1: " 'index($0, k) { v = substr($0, index($0, k) + length(k)); gsub(/[[:space:]]/, "", v); print v; exit }' <<<"$result"
}
seen_ip="$(field IP)"
https="$(field HTTPS)"
dns="$(field DNS)"

heading "Results"
check "$(ok [ "$dns" = "ok" ])" "DNS resolution from the private subnet ($dns)"
check "$(ok [ -n "$https" -a "$https" != "000" ])" "HTTPS to the internet (status $https)"
check "$(ok [ "$seen_ip" = "$EIP" ])" "Internet sees the private instance as $EIP (saw ${seen_ip:-nothing})"

echo
if [ "$problems" -eq 0 ]; then
  echo "${C_GREEN}${C_BOLD}fck-nat works:${C_RESET} private subnet $SUBNET reaches the internet through $EIP."
else
  echo "${C_RED}${C_BOLD}fck-nat test failed.${C_RESET} See docs/operations.md#troubleshooting."
  exit 1
fi
