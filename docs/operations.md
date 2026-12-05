# Operations

## Cost and sizing

On-demand, us-east-1, per month (730 hours). Other regions differ slightly.

| Instance | Arch | Sustained bandwidth | Cost/month |
|---|---|---|---|
| `t4g.nano` | Arm | ~32 Mbps | ~$3.06 |
| `t3.micro` (default) | x86 | ~64 Mbps | ~$7.59 |
| `c6gn.medium` | Arm | ~1.6 Gbps | ~$32.81 |
| `c7gn.medium` | Arm | ~3.1 Gbps | ~$48.25 |

Small instances can burst far above these figures (fck-nat quotes up to 5 Gbps on a `t4g.nano`), but only briefly; the column above is what they sustain. Instances with fewer than 32 vCPUs are capped at 5 Gbps to the internet in any case. Source: [fck-nat: choosing an instance size](https://fck-nat.dev/stable/choosing_an_instance_size/).

For comparison, a NAT Gateway is ~$32.85/month per AZ plus $0.045 for every GB it processes. Data transfer out to the internet ($0.09/GB for the first 10 TB) and the public IPv4 charge ($0.005/hour per address) apply to both.

Rules of thumb:

- Most workloads (updates, API calls, a few GB a day) fit a `t3.micro` or `t4g.nano` comfortably.
- If you move large amounts of data continuously, move up to `c6gn.medium` / `c7gn.medium`. Still far cheaper than a NAT Gateway at that volume.
- **CPU credits**: `t3`/`t4g` default to *unlimited* credits, so the instance never throttles but you pay a small surcharge if it runs above baseline CPU for long periods. Set `credit_specification = "standard"` to cap cost at the risk of throttling throughput.
- **Spot** (`use_spot_instances = true`) cuts the instance cost by roughly 60-70%. AWS can reclaim it; the Auto Scaling group replaces it after a 1-3 minute gap.
- **CloudWatch agent** (`use_cloudwatch_agent = true`) publishes network metrics for about $17/month in custom metrics, which can exceed the instance cost.

Change the size with **Change the instance size** in the `make` menu. It updates the launch template and then offers to replace the running instance (1-3 minutes without egress); until it is replaced the instance keeps its old type.

## Permissions

To deploy and destroy, the AWS session needs:

- **EC2**: `AllocateAddress`, `ReleaseAddress`, `CreateNetworkInterface`, `DeleteNetworkInterface`, `ModifyNetworkInterfaceAttribute`, `CreateSecurityGroup`, `DeleteSecurityGroup`, `AuthorizeSecurityGroup*`, `RevokeSecurityGroup*`, `CreateLaunchTemplate*`, `DeleteLaunchTemplate`, `RunInstances`, `CreateTags`, `Describe*`
- **Auto Scaling**: `CreateAutoScalingGroup`, `UpdateAutoScalingGroup`, `DeleteAutoScalingGroup`, `Describe*`
- **IAM**: `CreateRole`, `DeleteRole`, `CreatePolicy`, `DeletePolicy`, `CreatePolicyVersion`, `DeletePolicyVersion`, `AttachRolePolicy`, `DetachRolePolicy`, `CreateInstanceProfile`, `DeleteInstanceProfile`, `AddRoleToInstanceProfile`, `RemoveRoleFromInstanceProfile`, `PassRole`, `Get*`, `List*`, `TagRole`, `TagPolicy`, `TagInstanceProfile`
- **S3** on `fck-nat-tfstate-<account>-<region>`: create the bucket and configure versioning, encryption and public access block (first run only), then read and write objects
- **Route changes** (`make routes-apply`): `ec2:CreateRoute`, `ec2:ReplaceRoute`, `ec2:DeleteRoute`, `ec2:DescribeRouteTables`, `ec2:DescribeSubnets`
- **Test** (`make test`): see [testing.md](testing.md#3-automated-end-to-end-test)

The instance's own role is created by the module and only allows attaching its ENI, associating its Elastic IP and Session Manager.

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

The launch template always uses the newest fck-nat AMI unless you pin `ami_id`. When a new AMI is released, the next `plan` shows the launch template changing; `apply` updates it, but **the running instance is not replaced**, so egress is not interrupted unexpectedly. The same applies to `instance_type` changes.

To roll the instance onto the new template, at a quiet moment:

```bash
aws autoscaling start-instance-refresh --region eu-west-2 \
  --auto-scaling-group-name <name output> \
  --preferences MinHealthyPercentage=0
# or simply terminate the instance; the group replaces it
```

Expect 1-3 minutes without egress, then `make test`.

## Monitoring

Cheap options without the CloudWatch agent:

- **EC2 status check alarm** on the instance, or the Auto Scaling group metric `GroupInServiceInstances < 1`.
- **NetworkOut / NetworkIn** basic EC2 metrics on the instance (free, 5-minute resolution) show throughput.
- **CPU credit balance** (`CPUCreditBalance`) if you use `credit_specification = "standard"`.

With `use_cloudwatch_agent = true`, metrics appear in the `fck-nat` namespace, including `bw_out_allowance_exceeded` and `conntrack_allowance_exceeded`, which tell you when to move to a bigger instance.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `make apply` fails: "public_subnet_id ... is not in vpc_id" | The subnet belongs to another VPC. Check with `make discover`. |
| `make apply` fails creating the state bucket | The session lacks S3 permissions, or the bucket name is taken in another account: set `FCKNAT_STATE_BUCKET=my-unique-name`. |
| First deploy fails on the Auto Scaling group: "Authentication Failure. Launching EC2 instance failed" (or "capacity satisfied") | The instance launched before AWS had finished propagating the IAM role and instance profile created in the same apply. Deploy again a minute later (`make` offers to retry; the group is recreated). If it keeps failing, check the group's activity history in the EC2 console and that the account can launch instances in that region. |
| `EntityAlreadyExists` for the IAM role | Another deployment already uses this `name` (IAM names are account-wide). Set a distinct `name` in `deployment.hcl`. |
| Route script warns fck-nat's subnet has no internet gateway route | `public_subnet_id` is a private subnet. fck-nat must be in a public subnet. |
| A route table is listed under "Left alone" | Its default route goes to a transit gateway, VPN, peering or appliance, or no subnet uses it. Name it with `RT=rtb-...` if it should use fck-nat. |
| `make test`: "Static ENI ... is attached to an instance (none)" | The instance is still booting (wait 2 minutes), or the fck-nat service could not attach the ENI. Check `journalctl -u fck-nat` on the instance and the Auto Scaling group's activity history. |
| `make test`: Elastic IP not associated | Same as above; the service associates the Elastic IP right after attaching the ENI. If you use `existing_eip_allocation_id`, make sure that address is not associated with something else. |
| `make test` times out | The instance could not reach the internet to report. Check the subnet's network ACLs allow outbound 443 and return traffic (ephemeral ports 1024-65535), and that the fck-nat security group allows the subnet's CIDR (it allows every VPC CIDR by default). Re-run with `--keep` and read `aws ec2 get-console-output --latest`. |
| `make test` shows a different public IP | The subnet still routes through something else, for example a NAT gateway in a second route table. Run `make routes` to see the current state. |
| Private hosts lose connectivity after a few minutes of heavy use | Throughput above the instance's sustained baseline. Use a larger instance (see [sizing](#cost-and-sizing)). |
| Session Manager cannot reach the fck-nat instance | It needs outbound HTTPS from the public subnet (normally fine) and the Session Manager plugin locally. `attach_ssm_policy` must be `true`. |

## Destroying

Choose **Destroy fck-nat** in the `make` menu, or run `make destroy D=deployments/<name>` (the same steps). It:

1. **Checks the route tables.** If any still sends `0.0.0.0/0` to fck-nat, it will not destroy until none do. It offers to put them back as they were before fck-nat (the saved roll-back, for example back to your NAT gateway) or to remove the routes. If the roll-back fails, typically because that NAT gateway has since been deleted, it says so and asks again rather than carrying on. With no saved roll-back it only offers removal, and warns that those subnets lose internet access unless you give them another default route first.
2. **Destroys** with OpenTofu, which lists everything and asks you to type `yes`: the instance, Auto Scaling group, launch template, network interface, security group, IAM role, policy and instance profile, and the Elastic IP if the stack created it. The Auto Scaling group goes first (its instance is terminated), so the network interface and Elastic IP are free to delete afterwards. A destroy that stops part-way can simply be run again.
3. **Offers to delete the deployment folder** (its settings and roll-back scripts). Keep it to deploy the same thing again later.

A deploy that failed part-way (for example on the Auto Scaling group) can be destroyed the same way; whatever it did create is removed.

Without a terminal (CI), `make destroy` lists any routes still pointing at fck-nat and then runs `terragrunt destroy`; run `make routes-remove D=...` first.

- An Elastic IP created by the stack is released. Keep it by using `existing_eip_allocation_id` instead.
- The state bucket `fck-nat-tfstate-<account>-<region>` is kept. Delete it by hand once no deployments in that account and region remain.

## Undo scripts

Every route change (from the menu, after `make apply`, or `make routes-apply` / `routes-remove`) first writes `deployments/<name>/.fck-nat/undo-routes-<timestamp>.sh`. Each one restores the previous default routes exactly (for example, back to the original NAT gateway). **Roll back a route change** in the menu lists them newest first and runs the one you pick. A script runs every command even if one fails and reports which failed; a fully successful one is renamed `.done` so it is not offered again. The folder is git-ignored; copy a script somewhere safe if you will need it later, because the NAT gateway it points back to must still exist for it to work.
