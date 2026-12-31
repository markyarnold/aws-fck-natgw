# Architecture

## What a NAT does here

Instances in private subnets have no public IP. To reach the internet (package updates, third-party APIs, AWS public endpoints) their traffic must be translated to a public address. AWS's managed answer is the NAT Gateway, billed per hour **and** per GB processed. fck-nat does the same with an ordinary EC2 instance running Amazon Linux 2023 and a small service that, at boot, associates the Elastic IP, attaches the network interface, turns on IP forwarding and sets up `iptables` masquerading.

## Resources created per deployment

| Resource | Name | Purpose |
|---|---|---|
| Elastic IP | `fck-nat-<vpc>-<az>` | Fixed public source address for all NAT'd traffic (skipped if you supply `existing_eip_allocation_id`) |
| Network interface (static ENI) | same | Private-side interface. Route tables point `0.0.0.0/0` here. Source/destination check off. Survives instance replacement. |
| Security group | same | Ingress: all traffic from the VPC's CIDR blocks. Egress: everything. |
| IAM role, policy, instance profile | same | Lets the instance attach the static ENI and associate the Elastic IP (scoped by `Name` tag and allocation ID), and connect to Session Manager |
| Launch template | same | Latest fck-nat AMI for the instance's architecture, encrypted gp3 root volume, IMDSv2 required, user data writing `/etc/fck-nat.conf` |
| Auto Scaling group | same | Exactly one instance (`min = max = desired = 1`) in the public subnet. With `ha_mode = false` it is a plain EC2 instance instead, which nothing replaces if it fails. |
| Service role (shared) | `AWSServiceRoleForAutoScaling` | Auto Scaling's standard role, one per account. Created before the first apply only if the account does not have it; never deleted by this stack. |
| S3 bucket (shared) | `fck-nat-tfstate-<account>-<region>` | Terraform state with native S3 locking. Created once per account and region by Terragrunt; versioned, encrypted, TLS-only and with public access blocked. |

The infrastructure comes from the upstream module [`RaJiska/fck-nat/aws`](https://registry.terraform.io/modules/RaJiska/fck-nat/aws), the official Terraform module for fck-nat, pinned to 1.6.1. It is maintained by Doriann Corlouër (RaJiska); fck-nat itself is by Andrew Guenther. [`modules/fck-nat`](../modules/fck-nat) wraps it to add the Elastic IP, an account-safe default name, a VPC/subnet consistency check and the outputs the scripts use.

## Boot sequence

1. The Auto Scaling group launches an instance from the launch template. Its primary interface is a throwaway public ENI with an auto-assigned public IP.
2. User data writes `/etc/fck-nat.conf`:
   ```text
   eni_id=eni-...        # the static ENI
   eip_id=eipalloc-...   # the Elastic IP
   ```
   (plus two CloudWatch agent settings, empty unless you turn the agent on) and restarts the `fck-nat` service.
3. The service associates the Elastic IP with the public interface (replacing the auto-assigned IP), attaches the static ENI as a second interface, and sets up masquerading out through the public interface.
4. Traffic from private subnets follows `0.0.0.0/0` to the static ENI, is translated, and leaves from the Elastic IP through the internet gateway.

## Failure and replacement

If the instance fails its EC2 status check, is terminated, or its AZ capacity is reclaimed (Spot), the Auto Scaling group starts a new one. The new instance repeats the boot sequence and takes over **the same ENI and the same Elastic IP**, so:

- route tables never change,
- the public source IP never changes,
- the outage is the time to detect the failure and boot a replacement. Allow a few minutes; the [fck-nat docs](https://fck-nat.dev/stable/limitations/) say about 5. A failed status check takes longer than a terminated instance, because AWS waits a few minutes before giving up on it. Open connections are reset.

So what fck-nat calls "high-availability mode" is self-healing, not zero-downtime. If you need no single point of failure, see [multi-AZ](operations.md#multi-az).

## Why routes are not managed by Terraform

The upstream module can write the routes itself (`update_route_tables`). This stack deliberately does not:

- Cutting over from a NAT gateway is the one risky moment. Showing the exact changes, making them only when you say yes, and saving an undo script first makes it deliberate and reversible.
- Route tables usually belong to whoever manages the VPC (another stack, another team). Managing one route inside a table owned elsewhere causes drift fights.
- `terraform destroy` would silently delete the default routes.

`scripts/routes.sh` reads the deployment's outputs, inspects every route table in the VPC and works out `create-route` / `replace-route` changes only for private tables, plus their exact inverses. `make` (and the hook after `make apply`) shows them in plain words and asks before running them.

## Account and region handling

No credentials or account IDs are stored in the repo. The only account-specific values are the VPC and subnet IDs (and an Elastic IP allocation ID, if you supply one) in the deployment folders you create.

- Credentials and account: whatever AWS session is active when you run `make` or `terragrunt`.
- State bucket: `fck-nat-tfstate-<account id>-<region>`, worked out from that session. Override with `FCKNAT_STATE_BUCKET=...` if your organisation has a naming policy.
- State key: `<deployment folder name>/terraform.tfstate`, so deployment folder names must be unique within an account and region.
- Region: `aws_region` in each `deployment.hcl`.

Resources carry `Project = fck-nat`, `Deployment = <folder>`, `ManagedBy = terragrunt` and any `tags` from `deployment.hcl`. There are two exceptions: the Auto Scaling group gets only your own `tags` (the AWS provider does not apply default tags to it), and the state bucket gets none of them.
