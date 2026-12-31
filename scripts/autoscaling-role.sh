#!/usr/bin/env bash
# Makes sure Auto Scaling's service-linked role exists before an apply.
# Usage: scripts/autoscaling-role.sh <region>
#
# AWS creates this role by itself the first time an account makes an Auto
# Scaling group, then launches the instance a second or two later, before the
# role is usable. That first launch fails with "Authentication Failure.
# Launching EC2 instance failed". Creating the role beforehand and giving it
# time to settle avoids that. Runs from a Terragrunt hook before every apply;
# does nothing once the role exists, and never blocks the apply.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

REGION="${1:?usage: autoscaling-role.sh <region>}"
ROLE="AWSServiceRoleForAutoScaling"
WAIT_SECONDS="${FCKNAT_ROLE_WAIT:-30}"

command -v aws >/dev/null 2>&1 || exit 0

if err="$(aws iam get-role --region "$REGION" --role-name "$ROLE" --output text 2>&1 >/dev/null)"; then
  exit 0
fi
case "$err" in
  *NoSuchEntity*) ;;
  *) warn "Could not check for the $ROLE role; carrying on. AWS said: $err"; exit 0 ;;
esac

info "This account has not used Auto Scaling before. AWS needs its standard service role ($ROLE, free) before the first launch."
if have_tty && ! confirm_yes "Create it now?"; then
  warn "Skipped. AWS will create it during the deploy, and the first launch will probably fail; if so, try again."
  exit 0
fi
if ! err="$(aws iam create-service-linked-role --region "$REGION" --aws-service-name autoscaling.amazonaws.com --output text 2>&1 >/dev/null)"; then
  warn "Could not create it; carrying on. If the first launch fails, try again. AWS said: $err"
  exit 0
fi
info "Created $ROLE. Waiting $WAIT_SECONDS seconds for AWS to make it usable"
sleep "$WAIT_SECONDS"
