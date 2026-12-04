# fck-nat on AWS with Terragrunt

Replace an AWS NAT Gateway with [fck-nat](https://fck-nat.dev/stable/): a small EC2 instance running a purpose-built NAT AMI. Same job, a fraction of the price.

| Monthly cost, us-east-1, 1 TB of NAT traffic | NAT Gateway | fck-nat (t3.micro) |
|---|---|---|
| Hourly charge | $32.85 | $7.59 |
| Data processing ($0.045/GB on NAT Gateway) | $46.08 | $0 |
| Root volume (8 GB gp3) | - | $0.64 |
| **Total** | **~$79** | **~$8** |

Both also pay the normal public IPv4 charge (~$3.65/month) and internet data-transfer-out rates. The saving grows with traffic, because fck-nat has no per-GB processing fee. See [docs/operations.md](docs/operations.md#cost-and-sizing) for sizing.

## What you get

- **A Terragrunt stack** that deploys fck-nat into one public subnet of an existing VPC, using the official [`RaJiska/fck-nat/aws`](https://registry.terraform.io/modules/RaJiska/fck-nat/aws) module (pinned to 1.6.1).
- **A static Elastic IP**: every private subnet reaches the internet from one fixed address, ready for third-party allow-lists.
- **Self-healing**: the instance runs in a one-instance Auto Scaling group. A replacement picks up the same private network interface (ENI) and Elastic IP, so route tables never change.
- **Route commands printed after every apply**: the exact `aws ec2 create-route` / `replace-route` commands for your private route tables, plus the commands to undo them. One more command runs them for you.
- **A one-command end-to-end test** that proves a private subnet really leaves through the Elastic IP.
- **No account details in the repo**: it uses whatever AWS session you are logged in with. State goes to an S3 bucket named after that account and region, created on first run.

```mermaid
flowchart LR
  subgraph VPC
    subgraph Private subnets
      A[EC2 / Lambda / ECS ...]
    end
    subgraph Public subnet
      N["fck-nat instance<br/>(Auto Scaling group of 1)"]
      E["static ENI<br/>source/dest check off"]
    end
    RT["private route tables<br/>0.0.0.0/0 → static ENI"]
  end
  A --> RT --> E --> N -->|"Elastic IP"| IGW[Internet gateway] --> Internet((Internet))
```

More detail: [docs/architecture.md](docs/architecture.md).

## Prerequisites

| Tool | Version | Install (macOS) |
|---|---|---|
| Terragrunt | 1.x (tested with 1.1.0) | `brew install terragrunt` |
| OpenTofu **or** Terraform | 1.10 or newer | `brew install opentofu` (Terragrunt uses `tofu` by default; to use Terraform, `export TG_TF_PATH=terraform`) |
| AWS CLI | v2 | `brew install awscli` |
| jq, make, bash | any | `brew install jq` (make and bash ship with macOS) |

You also need:

- **An AWS session** for the target account: `aws sso login --profile x` then `export AWS_PROFILE=x`, or environment variables, or an instance role. Check it with `make check`.
- **Permissions** to manage EC2 (Elastic IPs, network interfaces, security groups, launch templates, instances), Auto Scaling, IAM (a role, a policy, an instance profile, `iam:PassRole`) and S3 (the state bucket). `AdministratorAccess` or `PowerUserAccess` plus IAM is enough; [docs/operations.md](docs/operations.md#permissions) has the detail.
- **A VPC with at least one public subnet**: its route table sends `0.0.0.0/0` to an internet gateway. fck-nat runs there.

## Quick start

```bash
# 1. Find your VPC and a public subnet
make discover REGION=eu-west-2
make discover REGION=eu-west-2 VPC=vpc-0abc...

# 2. Create a deployment and fill in region, VPC and public subnet
make new NAME=prod-eu-west-2
$EDITOR deployments/prod-eu-west-2/deployment.hcl

# 3. Deploy (about 2 minutes). The route commands print at the end.
make plan  D=deployments/prod-eu-west-2
make apply D=deployments/prod-eu-west-2

# 4. Point the private route tables at fck-nat (asks first, saves an undo script)
make routes-apply D=deployments/prod-eu-west-2

# 5. Prove it works
make test D=deployments/prod-eu-west-2
```

`D` defaults to `deployments/example`, so if you only have one deployment you can edit that folder and drop `D=...` everywhere.

### The only file you edit

`deployments/<name>/deployment.hcl`:

```hcl
locals {
  aws_region       = "eu-west-2"
  vpc_id           = "vpc-0123456789abcdef0"
  public_subnet_id = "subnet-0123456789abcdef0"   # a PUBLIC subnet
  instance_type    = "t3.micro"
  tags             = { Owner = "platform-team" }
}
```

Optional settings (Spot, CloudWatch agent, bringing your own Elastic IP, pinning the AMI...) are listed, commented out, in [the example](deployments/example/deployment.hcl). Every option is described in [modules/fck-nat/variables.tf](modules/fck-nat/variables.tf).

## Pointing the route tables at fck-nat

Nothing in the stack changes your route tables. After every `apply`, a Terragrunt hook prints something like this:

```text
fck-nat routing for vpc-0abc (eu-west-2)
  Static ENI (route target): eni-0f00
  Public egress IP (EIP):    18.130.1.2
  fck-nat availability zone: eu-west-2a

Left alone
  - rtb-0ccc (public): public, 0.0.0.0/0 -> igw-0ddd

Commands to send private subnets through fck-nat
# rtb-0aaa (private-a) subnets: subnet-01,subnet-02 (currently -> nat-0123)
aws ec2 replace-route --region eu-west-2 --route-table-id rtb-0aaa --destination-cidr-block 0.0.0.0/0 --network-interface-id eni-0f00

# rtb-0bbb (private-b) subnets: subnet-03
aws ec2 create-route --region eu-west-2 --route-table-id rtb-0bbb --destination-cidr-block 0.0.0.0/0 --network-interface-id eni-0f00

To undo
# rtb-0aaa (private-a) subnets: subnet-01,subnet-02 (back to nat-0123)
aws ec2 replace-route --region eu-west-2 --route-table-id rtb-0aaa --destination-cidr-block 0.0.0.0/0 --nat-gateway-id nat-0123
...
```

Copy and run the commands, or let the script run them:

| Command | What it does |
|---|---|
| `make routes` | Print the commands again. Changes nothing. |
| `make routes-apply` | Run them. Asks first, and saves an undo script in `deployments/<name>/.fck-nat/` before changing anything. |
| `make routes RT=rtb-a,rtb-b` | Use only these route tables (also works with `routes-apply`). |
| `make routes-remove` | Take fck-nat out of every route table that points at it (before a destroy). |

How it decides, per route table in the VPC:

- **Changed**: tables used by subnets whose `0.0.0.0/0` goes to a NAT gateway (`replace-route`), goes nowhere yet (`create-route`), or is a blackhole (`replace-route`).
- **Left alone**: public tables (`0.0.0.0/0` to an internet gateway), the table of fck-nat's own subnet (that would be a loop), tables no subnet uses, and tables whose default route goes to a transit gateway, VPN, peering connection or appliance. Name those with `RT=` if you really want to switch them.

Switching a route from a NAT gateway to fck-nat resets connections that were open at that moment, so do it in a quiet period.

## Testing

```bash
make test D=deployments/prod-eu-west-2
```

1. **Health checks**: the static ENI is attached to a running instance, source/destination checking is off, and the Elastic IP is on that instance.
2. **Picks a private subnet** whose route table already points at fck-nat (it prefers fck-nat's own AZ; choose one with `scripts/test.sh -d ... -s subnet-...`).
3. **Launches a throwaway Amazon Linux instance** with no public IP and no inbound rules. On boot it checks DNS, makes an HTTPS request, and asks `checkip.amazonaws.com` for its public IP. The script reads the answers from the instance's console output, so no SSH, SSM or IAM role is needed.
4. **Passes** if the public IP is your Elastic IP. The instance and its temporary security group are then deleted. As a safety net the instance also terminates itself after 20 minutes.

It takes 2-3 minutes and costs well under one cent.

Manual checks (Session Manager into any private instance, or into the fck-nat box itself) are in [docs/testing.md](docs/testing.md).

## Migrating off a NAT Gateway

1. `make apply`: fck-nat runs alongside the NAT gateway; nothing has changed yet.
2. `make routes-apply`: private route tables switch from the NAT gateway to fck-nat. The undo script points them back.
3. `make test`, and watch your applications for a while.
4. Delete the NAT gateway and release its Elastic IP in the console or CLI. **This stack never deletes a NAT gateway, and you pay for it until you do.** `make discover REGION=... VPC=...` lists the NAT gateways still in the VPC.

If partners allow-list the NAT gateway's IP, move that Elastic IP to fck-nat instead: delete the NAT gateway (which frees its Elastic IP), set `existing_eip_allocation_id` to it in `deployment.hcl`, and `make apply`. Expect a short gap in egress while you do it.

## Removing fck-nat

```bash
make routes-remove D=deployments/prod-eu-west-2   # or run the saved undo script to go back to a NAT gateway
make destroy       D=deployments/prod-eu-west-2
```

`make destroy` lists any route table still pointing at fck-nat before Terraform asks for confirmation. Those subnets lose internet access once fck-nat is gone. An Elastic IP created by the stack is released; one supplied with `existing_eip_allocation_id` is kept. The S3 state bucket is kept for other deployments.

## All make targets

```text
make help                     this list
make discover REGION= [VPC=]  list VPCs, or a VPC's subnets and NAT gateways
make new NAME=                create deployments/NAME from the example
make check                    show the AWS identity in use
make plan|apply|output|destroy [D=deployments/NAME]
make routes|routes-apply|routes-remove [D=...] [RT=rtb-a,rtb-b]
make test [D=...]
make fmt | make validate      formatting and offline checks
```

Plain Terragrunt works too: `cd deployments/<name> && terragrunt apply --backend-bootstrap` (the flag creates the state bucket on first run; the Makefile sets it for you). `terragrunt run --all apply` from `deployments/` applies every deployment.

## Repository layout

```text
root.hcl                     shared Terragrunt config: S3 state, provider, after-apply hook
deployments/example/         one folder per VPC (copy with `make new`)
  deployment.hcl             the settings you edit
  terragrunt.hcl             includes root.hcl; never edited
modules/fck-nat/             Terraform: Elastic IP + the upstream fck-nat module
scripts/routes.sh            prints / runs / undoes the route table changes
scripts/test.sh              end-to-end egress test
scripts/discover.sh          lists VPCs, subnets and NAT gateways
docs/                        architecture, testing, operations
```

## Further reading

- [docs/architecture.md](docs/architecture.md): what is created and how failover works
- [docs/testing.md](docs/testing.md): automated and manual tests
- [docs/operations.md](docs/operations.md): sizing and cost, permissions, multi-AZ, upgrades, monitoring, troubleshooting
- [fck-nat documentation](https://fck-nat.dev/stable/)
