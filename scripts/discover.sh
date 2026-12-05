#!/usr/bin/env bash
# Lists VPCs, their subnets (public or private) and any NAT gateways in a
# region, to help fill in deployment.hcl.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

usage() {
  cat <<EOF
Usage: scripts/discover.sh [-r REGION] [-v VPC_ID]

Without -v, lists the VPCs in the region. With -v, lists that VPC's subnets
(public = route table sends 0.0.0.0/0 to an internet gateway) and NAT gateways.
REGION defaults to AWS_REGION / AWS_DEFAULT_REGION / your profile's region.
EOF
}

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
VPC=""
while [ $# -gt 0 ]; do
  case "$1" in
    -r|--region) REGION="${2:?missing value for $1}"; shift 2 ;;
    -v|--vpc)    VPC="${2:?missing value for $1}"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *)           usage >&2; die "Unknown option: $1" ;;
  esac
done

require aws jq
[ -n "$REGION" ] || REGION="$(aws configure get region 2>/dev/null || true)"
[ -n "$REGION" ] || die "No region. Pass -r REGION (make discover REGION=eu-west-2)."

account="$(aws sts get-caller-identity --query Account --output text)" || die "No AWS session. Log in first (e.g. aws sso login)."
heading "Account $account, region $REGION"

if [ -z "$VPC" ]; then
  aws ec2 describe-vpcs --region "$REGION" --output json | jq -r '
    ["VPC", "CIDR", "DEFAULT", "NAME"],
    (.Vpcs[] | [.VpcId, .CidrBlock, (.IsDefault | tostring),
      ((.Tags // []) | map(select(.Key == "Name") | .Value | gsub("[[:cntrl:]]"; "?")) | first // "-")])
    | @tsv' | column -t -s $'\t'
  echo
  echo "Next: make discover REGION=$REGION VPC=<vpc-id>"
  exit 0
fi

rts="$(aws ec2 describe-route-tables --region "$REGION" --filters "Name=vpc-id,Values=$VPC" --output json)"
subnets="$(aws ec2 describe-subnets --region "$REGION" --filters "Name=vpc-id,Values=$VPC" --output json)"
nats="$(aws ec2 describe-nat-gateways --region "$REGION" --filter "Name=vpc-id,Values=$VPC" "Name=state,Values=available,pending" --output json)"

heading "Subnets in $VPC"
jq -r -n --argjson rts "$rts" --argjson subnets "$subnets" '
  ($rts.RouteTables | map(select(any(.Associations[]?; .Main == true))) | first) as $main
  | def rt_for($s): ([$rts.RouteTables[] | select(any(.Associations[]?; .SubnetId == $s))] | first) // $main;
  def default_target: (first(.Routes[]? | select(.DestinationCidrBlock == "0.0.0.0/0")) // null)
    | if . == null then "none" else (.NatGatewayId // .GatewayId // .TransitGatewayId // .NetworkInterfaceId // .InstanceId // .VpcPeeringConnectionId // "other") end;
  ["SUBNET", "AZ", "CIDR", "TYPE", "ROUTE TABLE", "0.0.0.0/0 ->", "NAME"],
  ($subnets.Subnets | sort_by(.AvailabilityZone)[]
    | . as $s | rt_for($s.SubnetId) as $rt | ($rt | default_target) as $t
    | [$s.SubnetId, $s.AvailabilityZone, ($s.CidrBlock // "-"),
       (if ($t | startswith("igw-")) then "PUBLIC" else "private" end),
       ($rt.RouteTableId // "-"), $t,
       (($s.Tags // []) | map(select(.Key == "Name") | .Value | gsub("[[:cntrl:]]"; "?")) | first // "-")])
  | @tsv' | column -t -s $'\t'

count="$(printf '%s' "$nats" | jq '.NatGateways | length')"
if [ "$count" -gt 0 ]; then
  heading "NAT gateways in $VPC (each costs ~\$33/month + \$0.045/GB processed)"
  printf '%s' "$nats" | jq -r '
    ["NAT GATEWAY", "SUBNET", "STATE", "PUBLIC IP"],
    (.NatGateways[] | [.NatGatewayId, .SubnetId, .State, (.NatGatewayAddresses[0].PublicIp // "-")])
    | @tsv' | column -t -s $'\t'
fi

echo
echo "Put the VPC and one PUBLIC subnet in deployments/<name>/deployment.hcl."
