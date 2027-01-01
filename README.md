# fck-nat on AWS with Terragrunt

Replace an AWS NAT Gateway with [fck-nat](https://fck-nat.dev/stable/): a small EC2 instance running a purpose-built NAT AMI. Same job, a fraction of the price.

fck-nat is the work of [Andrew Guenther](https://github.com/AndrewGuenther/fck-nat). This repository only wraps it in Terragrunt and some interactive tooling; see [Credits](#credits).

| Monthly cost, us-east-1, 1 TB of NAT traffic | NAT Gateway | fck-nat (t3.micro) |
|---|---|---|
| Hourly charge | $32.85 | $7.59 |
| Data processing ($0.045/GB on NAT Gateway) | $46.08 | $0 |
| Root volume (8 GB gp3) | - | $0.64 |
| **Total** | **~$79** | **~$8** |

Both also pay the normal public IPv4 charge (~$3.65/month) and internet data-transfer-out rates. The saving grows with traffic, because fck-nat has no per-GB processing fee. Prices are on-demand, checked on 31 December 2026. See [docs/operations.md](docs/operations.md#cost-and-sizing) for sizing.

The trade-off: it is one instance that you run. If it fails, a replacement starts by itself, but private subnets have no internet access for a few minutes. It also tops out at 5 Gbps. If you need more than that, or cannot tolerate a gap, keep the NAT Gateway.

## What you get

- **A Terragrunt stack** that deploys fck-nat into one public subnet of an existing VPC, using the official [`RaJiska/fck-nat/aws`](https://registry.terraform.io/modules/RaJiska/fck-nat/aws) module (pinned to 1.6.1).
- **A static Elastic IP**: every private subnet reaches the internet from one fixed address, ready for third-party allow-lists.
- **Self-healing**: the instance runs in a one-instance Auto Scaling group. A replacement picks up the same private network interface (ENI) and Elastic IP, so route tables never change.
- **One command, no files to edit**: `make` lists the VPCs and subnets in your account to pick from, deploys, switches your private route tables (after you say yes, with an undo saved), tests egress and offers to delete the NAT gateway it replaced.
- **An end-to-end test** that proves a private subnet really leaves through the Elastic IP.
- **No credentials or account IDs in the repo**: it uses whatever AWS session you are logged in with. State goes to an S3 bucket named after that account and region, created on first run. The deployment folders `make` writes do contain your VPC and subnet IDs, and are not git-ignored: think before committing them to a public fork.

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
| OpenTofu **or** Terraform | 1.10 or newer | `brew install opentofu` (Terragrunt uses `tofu` by default; to use Terraform, `export TG_TF_PATH=terraform`). `make fmt` and `make validate` always call `terraform`. |
| AWS CLI | v2 | `brew install awscli` |
| jq, make, bash | any | `brew install jq` (bash ships with macOS; make comes with the Xcode Command Line Tools, `xcode-select --install`) |

You also need:

- **An AWS session** for the target account: `aws sso login --profile x` then `export AWS_PROFILE=x`, or environment variables, or an instance role. Check it with `make check`.
- **Permissions** to manage EC2 (Elastic IPs, network interfaces, security groups, launch templates, instances), Auto Scaling, IAM (a role, a policy, an instance profile, `iam:PassRole`) and S3 (the state bucket). `AdministratorAccess` or `PowerUserAccess` plus IAM is enough; [docs/operations.md](docs/operations.md#permissions) has the detail.
- **A VPC with at least one public subnet**: its route table sends `0.0.0.0/0` to an internet gateway. fck-nat runs there.

## Quick start

```bash
make
```

That's it. It asks a few questions; where there is a sensible answer it is shown in brackets and Enter accepts it. Anything that changes your network defaults to **no**.

1. **AWS account**: shows who you are logged in as and asks to confirm (offers `aws sso login` if your SSO session has expired).
2. **Region, VPC and public subnet**: Enter accepts your configured region, or type another. The VPC and subnet are picked from numbered lists of what is in your account. It pre-selects the VPC that has a NAT gateway and a public subnet in the same AZ as it, and shows what your private subnets use today.
3. **Size**: `t3.micro` by default; `t4g.nano` is cheapest.
4. **Name**: for the deployment folder, suggested from the VPC's name and the AZ (for example `main-vpc-a`).
5. **Deploy**: OpenTofu shows what it will create and asks you to type `yes` (about 2 minutes). If it fails, `make` says why it most likely failed and offers to wait and try again.
6. **Switch the routes**: lists, in plain words, which private route tables will move from the NAT gateway to fck-nat, shows how your outbound IP will change and asks whether anything allow-lists the old one, then asks before switching. An undo script is saved before anything changes.
7. **Test**: launches a throwaway instance in a private subnet and checks the internet sees it as your Elastic IP (about 3 minutes, under one cent).
8. **Clean up**: if a NAT gateway is no longer used by any route table, offers to delete it, then either [moves its IP to fck-nat](#keeping-a-nat-gateways-ip) or offers to release it. That is where the saving starts.

Run `make` again at any time for the menu:

```text
What would you like to do? (q quits)
   1) Set up fck-nat for a VPC
   2) Manage prod-a (vpc-0abc, eu-west-2)
   3) Quit

prod-a: vpc-0abc in eu-west-2, t3.micro

What would you like to do?
   1) Deploy or update
   2) Check routes / switch private subnets to fck-nat
   3) Test internet access through fck-nat
   4) Delete unused NAT gateways, or move their IP to fck-nat
   5) Roll back a route change
   6) Change the instance size
   7) Destroy fck-nat
   8) Back
```

A deployment folder that exists but has no VPC chosen yet (for example one copied from the example by hand) appears as **Finish setting up <name>**; finishing it keeps any other settings you put in it.

Each deployment's settings are saved in `deployments/<name>/deployment.hcl`. You never need to open it, but you can: the optional settings (Spot, CloudWatch agent, bringing your own Elastic IP, pinning the AMI...) are listed there, commented out, and described in [modules/fck-nat/variables.tf](modules/fck-nat/variables.tf).

## How routes are chosen

Nothing in the Terraform stack changes your route tables; the route step does, and only after you say yes. For each route table in the VPC:

- **Switched**: tables used by subnets whose `0.0.0.0/0` goes to a NAT gateway, goes nowhere yet, or is a blackhole.
- **Left alone**: public tables (`0.0.0.0/0` to an internet gateway), the table of fck-nat's own subnet (that would be a loop), tables no subnet uses, and tables whose default route goes to a transit gateway, VPN, peering connection or appliance.

To switch a table with no subnets, or one that goes to a transit gateway, VPN, peering connection or appliance, name it: `make routes-apply D=deployments/<name> RT=rtb-...`. Public tables and fck-nat's own table are always refused.

Switching resets connections that were open at that moment, so do it in a quiet period. "Roll back a route change" in the menu puts every table back as it was (for example, back to the NAT gateway, as long as you have not deleted it). The one exception is a route that was already a blackhole: it is removed, not restored.

## Testing

The test runs as part of `make` and from the menu. What it does:

1. **Health checks**: the static ENI is attached to a running instance, source/destination checking is off, and the Elastic IP is on that instance (it waits up to 4 minutes for a freshly started instance).
2. **Picks a private subnet** whose route table points at fck-nat, preferring fck-nat's own AZ.
3. **Launches a throwaway Amazon Linux instance** with no public IP and no inbound rules. On boot it checks DNS, makes an HTTPS request, and asks `checkip.amazonaws.com` for its public IP. The answers are read from its console output, so no SSH, SSM or IAM role is needed.
4. **Passes** if DNS and HTTPS work and the public IP is your Elastic IP. The instance and its temporary security group are then deleted; as a safety net the instance also terminates itself after 20 minutes.

Manual checks (Session Manager into a private instance, or into the fck-nat box) are in [docs/testing.md](docs/testing.md).

## Keeping a NAT gateway's IP

fck-nat starts with a new Elastic IP, so switching the routes changes the address the outside world sees. If a firewall, partner or API only accepts the old one, it will refuse your traffic. `make` shows both addresses before the switch and asks whether anything allow-lists the old one. If you say yes (or are not sure, and just press Enter), then after the test it:

1. deletes the NAT gateway (it asks first) and waits for AWS to free the address,
2. puts that address on the running fck-nat instance, with no restart,
3. saves it as `existing_eip_allocation_id` in `deployment.hcl` and applies it, so a replacement instance comes back on it. This releases fck-nat's temporary address.

Between the switch and step 2, traffic leaves from the temporary address: about 5 minutes if you test and delete straight away. AWS does not free the old address until the NAT gateway has gone, so this gap cannot be avoided. Do it at a quiet time.

If it is interrupted, or you said no to deleting the NAT gateway, choose **Delete unused NAT gateways, or move their IP to fck-nat** in the menu to carry on. Do not release the old address in the AWS console: you cannot count on getting it back.

One fck-nat has one public IP. If you are replacing several NAT gateways, it can keep one of their addresses; to keep one per AZ, run [one fck-nat per AZ](docs/operations.md#multi-az).

Without `make`, do the same by hand: once the NAT gateway is deleted, associate its Elastic IP with the fck-nat instance's first network interface (allowing reassociation), and only then set `existing_eip_allocation_id` and apply. Applying first releases the address in use and cuts the private subnets off until the instance is replaced.

## Removing fck-nat

Choose **Destroy fck-nat** in the menu (or run `make destroy D=deployments/<name>`). It will not destroy while any route table still sends traffic to fck-nat: it first offers to put those tables back as they were (for example, back to your NAT gateway) or to remove the routes, and checks again afterwards. OpenTofu then lists everything it deletes and asks you to type `yes`. An Elastic IP created by the stack is released; one supplied with `existing_eip_allocation_id` is kept. The S3 state bucket is kept for other deployments. Details: [docs/operations.md](docs/operations.md#destroying).

## If something goes wrong

[docs/operations.md](docs/operations.md#troubleshooting) has a troubleshooting table. The most common first-run problem is the deploy failing on the Auto Scaling group with "Authentication Failure. Launching EC2 instance failed": the instance was launched before AWS had finished setting up an IAM role created moments earlier. It mostly affects accounts that have never used Auto Scaling, so `make` offers to create Auto Scaling's service role first. If it still happens, accept `make`'s offer to try again (or choose **Deploy or update**).

## For scripts and CI

The main steps are also plain targets. `apply`, `destroy`, `routes-apply` and `routes-remove` ask for confirmation. `D` is the deployment folder.

```text
make                          interactive set-up and menu
make help                     this list
make discover REGION= [VPC=]  list VPCs, or a VPC's subnets and NAT gateways
make new NAME=                create deployments/NAME from the example (then edit it)
make check                    show the AWS identity in use
make init|plan|apply|output|destroy D=deployments/NAME
make routes|routes-apply|routes-remove D=... [RT=rtb-a,rtb-b]
make test D=...
make fmt | make validate      formatting and static checks (no AWS session needed)
```

`make apply` asks whether to switch the routes and run the test when it finishes.

Without a terminal (CI) nobody can answer the prompts, so give the approval up front:

```bash
# Deploy. Prints the aws ec2 route commands and their undo; changes no routes.
TF_CLI_ARGS_apply=-auto-approve make apply D=deployments/prod
# Switch the routes, then test.
scripts/routes.sh -d deployments/prod --apply --yes
make test D=deployments/prod
# Take fck-nat out of the route tables, then destroy it.
scripts/routes.sh -d deployments/prod --remove --apply --yes
TF_CLI_ARGS_destroy=-auto-approve make destroy D=deployments/prod
```

Plain Terragrunt works too: `cd deployments/<name> && terragrunt apply --backend-bootstrap`.

## Repository layout

```text
Makefile                     `make` and the individual targets
root.hcl                     shared Terragrunt config: S3 state, provider, apply hooks
deployments/<name>/          one folder per fck-nat, written by `make`
  deployment.hcl             its settings
  terragrunt.hcl             includes root.hcl; never edited
  .fck-nat/                  route undo scripts and cached outputs (git-ignored)
deployments/example/         template for hand-made deployments
modules/fck-nat/             Terraform: Elastic IP + the upstream fck-nat module
scripts/fck-nat.sh           the interactive front end (`make`)
scripts/routes.sh            shows / runs / undoes the route table changes
scripts/test.sh              end-to-end egress test
scripts/autoscaling-role.sh  creates Auto Scaling's service role if the account lacks it
scripts/discover.sh          lists VPCs, subnets and NAT gateways
scripts/lib.sh               helpers shared by the scripts
docs/                        architecture, testing, operations, task list
```

## Further reading

- [docs/architecture.md](docs/architecture.md): what is created and how failover works
- [docs/testing.md](docs/testing.md): automated and manual tests
- [docs/operations.md](docs/operations.md): sizing and cost, permissions, multi-AZ, upgrades, monitoring, troubleshooting
- [fck-nat documentation](https://fck-nat.dev/stable/)

## Credits

The hard part was done by other people:

- **[fck-nat](https://github.com/AndrewGuenther/fck-nat)**, the NAT AMI and the service that runs on it, was created by [Andrew Guenther](https://github.com/AndrewGuenther) (MIT licence).
- **[terraform-aws-fck-nat](https://github.com/RaJiska/terraform-aws-fck-nat)**, the official Terraform module this stack deploys, is maintained by [Doriann Corlouër (RaJiska)](https://github.com/RaJiska) (MIT licence).

This repository adds the Terragrunt configuration, an Elastic IP, and the scripts for set-up, route switching, testing and clean-up. If fck-nat saves you money, consider supporting it through its GitHub page.

## Licence

[MIT](LICENSE). fck-nat and the Terraform module are separate projects with their own MIT licences.
