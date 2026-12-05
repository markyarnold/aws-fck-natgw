# Task list

Status values: pending, in progress, built, verified, deferred, dropped. Dates are when the status was set.

| # | Task | Size | Depends on | Done when | Status |
|---|------|------|------------|-----------|--------|
| 1 | Research fck-nat docs and the upstream `RaJiska/fck-nat/aws` module (v1.6.1) | S | - | Inputs, HA mode, EIP handling and IAM needs are known | verified 2026-12-04 |
| 2 | Terraform wrapper module `modules/fck-nat` (EIP + upstream module + outputs) | M | 1 | `terraform validate` passes | verified offline 2026-12-04 |
| 3 | Terragrunt root (`root.hcl`): S3 state per account/region, provider, after-apply hook | M | 2 | Config renders (`terragrunt render`) with a stub account ID | verified offline 2026-12-04 |
| 4 | Example deployment (`deployments/example`) with a single file to edit | S | 3 | Copying the folder and editing `deployment.hcl` is all a user does | built 2026-12-04 |
| 5 | `scripts/routes.sh`: print (and optionally run) route commands, with rollback | M | 2 | Prints create/replace/undo commands; hook and --apply paths work | verified against a mocked AWS CLI 2026-12-04 |
| 6 | `scripts/test.sh`: launch a throwaway private instance and check its egress IP is the EIP | M | 5 | Pass, fail and no-routes paths behave; cleans up after itself | verified against a mocked AWS CLI 2026-12-04 |
| 7 | Makefile wrapper (`make apply`, `make routes`, `make test`, ...) | S | 3-6 | `make help` lists every target; `make validate` passes | verified 2026-12-04 |
| 8 | README and docs (architecture, testing, operations, cost) | M | 2-7 | A new user can deploy, route, test and roll back from the README alone | built 2026-12-04 |
| 9 | First real deployment in an AWS account | M | 1-8 | `make test` passes in a real VPC | in progress 2026-12-05: first `make apply` (deployments/dev-relay) failed because deployment.hcl still had the placeholder VPC and subnet IDs; nothing was created. Next: the owner runs `make` and picks dev-relay (task 12). |
| 10 | Run shellcheck over `scripts/` | S | 5-6 | No warnings | verified 2026-12-04 (shellcheck 0.12.0; fixed 5 SC2337 pipe races, 3 false positives annotated) |
| 11 | Reject the example placeholder IDs with a clear message | S | 2 | Applying with the placeholder `vpc_id` / `public_subnet_id` fails at variable validation, naming `make discover` | verified 2026-12-05 (plan with placeholders shows both messages) |
| 12 | Interactive front end: `make` walks through setup (pick region, VPC, public subnet, size from live AWS lists), deploys, switches routes, tests and offers to delete the now-unused NAT gateway; a menu manages existing deployments (update, routes, test, roll back, destroy). No file editing or copy-pasting. | L | 2-8 | A new user goes from `make` to a passing test answering only prompts; `make apply` also asks before switching routes | verified 2026-12-05 against a mocked AWS CLI and Terragrunt in a pseudo-terminal: first-time setup to passing test, finishing a half-set-up folder (keeps its other settings), declining routes, NAT gateway delete and EIP release, roll-back, destroy, `make apply` hook with and without a terminal. Not yet run against real AWS (task 9). Owner asked for it because the command-printing flow was "copy paste hell". |
