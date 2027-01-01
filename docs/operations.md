# Operations

## Cost and sizing

On-demand Linux prices, us-east-1, per month (730 hours), checked on 31 December 2026. Other regions differ.

| Instance | Arch | Sustained bandwidth | Cost/month |
|---|---|---|---|
| `t4g.nano` | Arm | ~32 Mbps | ~$3.07 |
| `t3.micro` (default) | x86 | ~64 Mbps | ~$7.59 |
| `c6gn.medium` | Arm | ~1.6 Gbps | ~$31.54 |
| `c7gn.medium` | Arm | ~3.1 Gbps | ~$45.55 |

Small instances can burst far above these figures (fck-nat quotes up to 5 Gbps on a `t4g.nano`), but only briefly; the column above is what they sustain. Instances with fewer than 32 vCPUs are capped at 5 Gbps to the internet in any case. Sources: [AWS on-demand pricing](https://aws.amazon.com/ec2/pricing/on-demand/), [AWS instance type specifications](https://docs.aws.amazon.com/ec2/latest/instancetypes/instance-types.html) and [fck-nat: choosing an instance size](https://fck-nat.dev/stable/choosing_an_instance_size/), whose table shows slightly higher prices for the last two.

For comparison, a NAT Gateway is ~$32.85/month per AZ plus $0.045 for every GB it processes. Data transfer out to the internet ($0.09/GB for the first 10 TB) and the public IPv4 charge ($0.005/hour per address) apply to both.

Rules of thumb:

- Most workloads (updates, API calls, a few GB a day) fit a `t3.micro` or `t4g.nano` comfortably.
- If you move large amounts of data continuously, move up to `c6gn.medium` / `c7gn.medium`. Still far cheaper than a NAT Gateway at that volume.
- **CPU credits**: `t3`/`t4g` default to *unlimited* credits, so the instance never throttles but you pay a small surcharge if it runs above baseline CPU for long periods. Set `credit_specification = "standard"` to cap cost at the risk of throttling throughput.
- **Spot** (`use_spot_instances = true`) often cuts the instance cost by half or more; it varies by type, AZ and time. AWS can reclaim it; the Auto Scaling group then replaces it, with a gap of a few minutes.
- **CloudWatch agent** (`use_cloudwatch_agent = true`) publishes network metrics for about $17/month in custom metrics, which can exceed the instance cost.

Change the size with **Change the instance size** in the `make` menu. It updates the launch template and then offers to replace the running instance (a few minutes without egress); until it is replaced the instance keeps its old type.

## Permissions

To deploy and destroy, the AWS session needs the following. The list is worked out from what the stack creates and has not been tested as a least-privilege policy, so expect to adjust it.

- **EC2**: `AllocateAddress`, `ReleaseAddress`, `DisassociateAddress`, `CreateNetworkInterface`, `DeleteNetworkInterface`, `ModifyNetworkInterfaceAttribute`, `CreateSecurityGroup`, `DeleteSecurityGroup`, `AuthorizeSecurityGroup*`, `RevokeSecurityGroup*`, `CreateLaunchTemplate*`, `DeleteLaunchTemplate`, `RunInstances`, `CreateTags`, `DeleteTags`, `Describe*`
- **Auto Scaling**: `CreateAutoScalingGroup`, `UpdateAutoScalingGroup`, `DeleteAutoScalingGroup`, `CreateOrUpdateTags`, `DeleteTags`, `Describe*`, and `StartInstanceRefresh` to replace the instance from the menu
- **IAM**: `CreateRole`, `DeleteRole`, `CreatePolicy`, `DeletePolicy`, `CreatePolicyVersion`, `DeletePolicyVersion`, `AttachRolePolicy`, `DetachRolePolicy`, `CreateInstanceProfile`, `DeleteInstanceProfile`, `AddRoleToInstanceProfile`, `RemoveRoleFromInstanceProfile`, `PassRole`, `Get*`, `List*`, `TagRole`, `TagPolicy`, `TagInstanceProfile`, and `CreateServiceLinkedRole` if the account has never used Auto Scaling
- **S3** on `fck-nat-tfstate-<account>-<region>`: create the bucket and configure versioning, encryption, bucket policy and public access block (first run only), then list the bucket and read, write and delete objects (each run deletes its lock file)
- **SSM**, only with `use_cloudwatch_agent = true`: create, read, tag and delete the agent's configuration parameter
- **Route changes** (`make routes-apply`): `ec2:CreateRoute`, `ec2:ReplaceRoute`, `ec2:DeleteRoute`, `ec2:DescribeRouteTables`, `ec2:DescribeSubnets`, and `ec2:DescribeNatGateways` to show your current outbound IP
- **Deleting the old NAT gateway** (from the menu): `ec2:DescribeNatGateways`, `ec2:DeleteNatGateway`, `ec2:ReleaseAddress`, and `ec2:AssociateAddress` to move its IP to fck-nat
- **Test** (`make test`): see [testing.md](testing.md#3-automated-end-to-end-test)

The instance's own role is created by the module and only allows attaching its ENI, associating its Elastic IP and Session Manager (plus reading its configuration and publishing metrics when the CloudWatch agent is on).

## Multi-AZ

One fck-nat lives in one AZ. Subnets in other AZs can use it (the route script notes this), but:

- cross-AZ traffic costs $0.01/GB each way, and
- if that AZ has an outage, every private subnet loses internet access.

For AZ independence, run one fck-nat per AZ: run `make`, choose **Set up fck-nat for a VPC** once per AZ, and pick a public subnet in a different AZ each time (the suggested names end in the AZ letter, and the resource names include the AZ, so they never collide). Answer **no** when it offers to switch the routes, then send each AZ's private route tables to its own fck-nat:

```bash
make routes-apply D=deployments/prod-a RT=rtb-private-a
make routes-apply D=deployments/prod-b RT=rtb-private-b
```

This needs one private route table per AZ, which is the usual layout. Each fck-nat has its own Elastic IP; allow-list both.

## Upgrading the AMI or instance type

The launch template always uses the newest fck-nat AMI unless you pin `ami_id`. When a new AMI is released, the next `plan` shows the launch template changing; `apply` updates it, but **the running instance is not replaced**, so egress is not interrupted unexpectedly. The same applies to `instance_type` and `existing_eip_allocation_id` changes.

To roll the instance onto the new template, at a quiet moment, choose **Change the instance size** in the menu, pick the size you already have and say yes to replacing it. Or from the command line:

```bash
aws autoscaling start-instance-refresh --region eu-west-2 \
  --auto-scaling-group-name <name output> \
  --preferences MinHealthyPercentage=0
# or simply terminate the instance; the group replaces it
```

Expect a few minutes without egress, then `make test`.

## Monitoring

Cheap options without the CloudWatch agent:

- **EC2 status check alarm** on the instance, or the Auto Scaling group metric `GroupInServiceInstances < 1`.
- **NetworkOut / NetworkIn** basic EC2 metrics on the instance (free, 5-minute resolution) show throughput.
- **CPU credit balance** (`CPUCreditBalance`) if you use `credit_specification = "standard"`.

With `use_cloudwatch_agent = true`, metrics appear in the `fck-nat` namespace, including `ethtool_bw_out_allowance_exceeded` and `ethtool_conntrack_allowance_exceeded`, which tell you when to move to a bigger instance.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `make apply` fails: "public_subnet_id ... is not in vpc_id" | The subnet belongs to another VPC. Check with `make discover`. |
| `make apply` fails creating the state bucket | The session lacks S3 permissions, or the bucket name is taken in another account: set `FCKNAT_STATE_BUCKET=my-unique-name`. |
| First deploy fails on the Auto Scaling group: "Authentication Failure. Launching EC2 instance failed" (or "capacity satisfied") | The instance launched before AWS had finished setting up an IAM role created moments earlier. The usual culprit is Auto Scaling's own service role (`AWSServiceRoleForAutoScaling`), which AWS creates the first time an account makes an Auto Scaling group. Every apply checks for it and creates it first if it is missing, so this should only appear if that was declined or not permitted. Deploy again a minute later (`make` offers to retry; the group is recreated). If it keeps failing, check the group's activity history in the EC2 console and that the account can launch instances in that region. |
| `EntityAlreadyExists` for the IAM role | Another deployment already uses this `name` (IAM names are account-wide). Set a distinct `name` in `deployment.hcl`. |
| Route script warns fck-nat's subnet has no internet gateway route | `public_subnet_id` is a private subnet. fck-nat must be in a public subnet. |
| A route table is listed under "Left alone" | Its default route goes to a transit gateway, VPN, peering or appliance, or no subnet uses it. Name it with `RT=rtb-...` if it should use fck-nat. |
| `make test`: "Static ENI ... is attached to an instance (none)" | The test already waited 4 minutes, so either a replacement is still on its way (try again shortly) or the fck-nat service could not attach the ENI. Check `journalctl -u fck-nat` on the instance and the Auto Scaling group's activity history. |
| A firewall or partner refuses traffic after the switch | Your outbound IP changed. If the NAT gateway's old address still exists, [move it to fck-nat](../README.md#keeping-a-nat-gateways-ip); otherwise have them allow-list the new one (`eip_public_ip` in `make output`). |
| `make test`: Elastic IP not associated | Same as above; the service associates the Elastic IP just before attaching the ENI. If you have just changed `existing_eip_allocation_id`, the instance must be [replaced](#upgrading-the-ami-or-instance-type) to pick it up. Also make sure that address is not still held by a NAT gateway. |
| `make test` times out | The instance could not reach the internet to report. Check the subnet's network ACLs allow outbound 443 and return traffic (ephemeral ports 1024-65535), and that the fck-nat security group allows the subnet's CIDR (it allows every VPC CIDR by default). Re-run with `scripts/test.sh -d deployments/<name> --keep` and read `aws ec2 get-console-output --latest`. |
| `make test` shows a different public IP | The subnet still routes through something else, for example a NAT gateway in a second route table. Run `make routes` to see the current state. |
| Private hosts lose connectivity after a few minutes of heavy use | Throughput above the instance's sustained baseline. Use a larger instance (see [sizing](#cost-and-sizing)). |
| Session Manager cannot reach the fck-nat instance | It needs outbound HTTPS from the public subnet (normally fine) and the Session Manager plugin locally. `attach_ssm_policy` must be `true`. |

## Destroying

Choose **Destroy fck-nat** in the `make` menu, or run `make destroy D=deployments/<name>` (the same steps). It:

1. **Checks the route tables.** If any still sends `0.0.0.0/0` to fck-nat, it will not destroy until none do. It offers to put them back as they were before fck-nat (the saved roll-back, for example back to your NAT gateway) or to remove the routes. If the roll-back fails, typically because that NAT gateway has since been deleted, it says so and asks again rather than carrying on. With no saved roll-back it only offers removal, and warns that those subnets lose internet access unless you give them another default route first.
2. **Destroys** with OpenTofu, which lists everything and asks you to type `yes`: the instance, Auto Scaling group, launch template, network interface, security group, IAM role, policy and instance profile, and the Elastic IP if the stack created it. The Auto Scaling group goes first (its instance is terminated), so the network interface and Elastic IP are free to delete afterwards. A destroy that stops part-way can simply be run again.
3. **Offers to delete the deployment folder** (its settings and roll-back scripts). Keep it to deploy the same thing again later.

A deploy that failed part-way (for example on the Auto Scaling group) can be destroyed the same way; whatever it did create is removed.

Without a terminal (CI), `make destroy` only lists any routes still pointing at fck-nat and then runs `terragrunt destroy`, which needs its approval up front. Take the routes out first:

```bash
scripts/routes.sh -d deployments/<name> --remove --apply --yes
TF_CLI_ARGS_destroy=-auto-approve make destroy D=deployments/<name>
```

In every case:

- An Elastic IP created by the stack is released. Keep it by using `existing_eip_allocation_id` instead.
- The state bucket `fck-nat-tfstate-<account>-<region>` is kept. Delete it by hand once no deployments in that account and region remain.

## Undo scripts

Every route change (from the menu, after `make apply`, or `make routes-apply` / `routes-remove`) first writes `deployments/<name>/.fck-nat/undo-routes-<timestamp>.sh`. Each one puts the default routes back as they were (for example, to the original NAT gateway), except that a route that was already a blackhole is removed rather than restored. **Roll back a route change** in the menu lists them newest first and runs the one you pick. A script runs every command even if one fails and reports which failed; a fully successful one is renamed `.done` so it is not offered again. The folder is git-ignored; copy a script somewhere safe if you will need it later, because the NAT gateway it points back to must still exist for it to work.
