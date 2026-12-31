# Testing

## 1. Static checks (no AWS session needed)

```bash
make validate
```

Checks formatting of the Terraform and HCL files, runs `terraform validate` on the module and syntax-checks the scripts (and runs `shellcheck` if you have it). It needs the `terraform` binary, and internet access the first time to download the module and providers. It also checks your own deployment folders; `make fmt` fixes any formatting it complains about.

## 2. Plan

```bash
make plan D=deployments/<name>
```

A first plan adds 9 resources (plus an SSM parameter with the CloudWatch agent): the Elastic IP, ENI, security group, IAM role, policy, attachment and instance profile, launch template and Auto Scaling group. The S3 state bucket is created before the plan if it does not exist yet.

## 3. Automated end-to-end test

`make` offers it straight after switching the routes, and the menu has **Test internet access through fck-nat**. From a script:

```bash
make test D=deployments/<name>
# or choose the subnet:
scripts/test.sh -d deployments/<name> -s subnet-0abc...
```

What it does:

| Step | Checks |
|---|---|
| fck-nat health | Static ENI attached to a running instance; source/destination check off; Elastic IP associated with that instance |
| Subnet choice | Finds a subnet whose route table sends `0.0.0.0/0` to the static ENI, preferring fck-nat's own AZ |
| Throwaway instance | Launches Amazon Linux 2023 (`t3.micro`) with **no public IP** and a temporary security group with **no inbound rules** |
| On the instance | DNS lookup; HTTPS request to `aws.amazon.com`; public IP from `https://checkip.amazonaws.com` |
| Result | Read from the instance's console output (`ec2:GetConsoleOutput`), so no SSH key, Session Manager or IAM role is involved |
| Pass | DNS and HTTPS work, and the public IP the internet sees equals the deployment's Elastic IP |

Cleanup: the instance is terminated and the security group deleted when the script exits, including on Ctrl-C or failure. The instance also shuts itself down (and so terminates) after 20 minutes in case the script is killed. `--keep` leaves it running for debugging.

The test needs `ec2:RunInstances`, `ec2:TerminateInstances`, `ec2:CreateSecurityGroup`, `ec2:DeleteSecurityGroup`, `ec2:CreateTags`, `ec2:GetConsoleOutput`, `ec2:Describe*` and `ssm:GetParameter`.

Sample output:

```text
1/3  fck-nat health (vpc-0abc, eu-west-2)
  [PASS] Static ENI eni-0f00 is attached to an instance (i-0nat, status in-use)
  [PASS] Source/destination check is off on eni-0f00
  [PASS] fck-nat instance i-0nat is running (running)
  [PASS] Elastic IP 18.130.1.2 is associated with the fck-nat instance (i-0nat)

2/3  Choosing a private subnet routed through fck-nat
==> Using subnet-01 (routed through eni-0f00)

3/3  Launching a throwaway test instance (no public IP)
...
Results
  [PASS] DNS resolution from the private subnet (ok)
  [PASS] HTTPS to the internet (status 200)
  [PASS] Internet sees the private instance as 18.130.1.2 (saw 18.130.1.2)

fck-nat works: private subnet subnet-01 reaches the internet through 18.130.1.2.
```

## 4. Manual test from one of your own private instances

From any instance in a routed private subnet (Session Manager shown; SSH through a bastion works the same):

```bash
aws ssm start-session --target i-0yourprivateinstance --region eu-west-2

curl -s https://checkip.amazonaws.com     # must print the Elastic IP
curl -sI https://aws.amazon.com | head -1  # HTTP/2 200 (or a redirect)
```

Get the Elastic IP with `make output D=deployments/<name>` (`eip_public_ip`).

Note: Session Manager itself needs outbound HTTPS (or VPC endpoints), so a private instance that was relying on the NAT gateway for Session Manager will only reconnect once fck-nat is routing.

## 5. Inspect the fck-nat instance itself

Session Manager is enabled on fck-nat by default (`attach_ssm_policy = true`) and needs the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html):

```bash
# Find the instance
aws ec2 describe-network-interfaces --region eu-west-2 --network-interface-ids <eni_id> \
  --query 'NetworkInterfaces[0].Attachment.InstanceId' --output text

aws ssm start-session --region eu-west-2 --target i-0nat

# On the instance
cat /etc/fck-nat.conf                 # eni_id and eip_id should be set
sudo systemctl status fck-nat         # inactive (dead), status=0/SUCCESS is normal: it runs once at boot
sudo journalctl -u fck-nat --no-pager # EIP associate / ENI attach messages, then "Done!"
ip -br addr                           # two interfaces: public and the static ENI
sudo iptables -t nat -S POSTROUTING   # MASQUERADE rule
sysctl net.ipv4.ip_forward            # = 1
curl -s https://checkip.amazonaws.com # the Elastic IP
```

## 6. Failover test (optional)

Proves self-healing: terminate the instance and watch the Auto Scaling group replace it.

```bash
aws ec2 terminate-instances --region eu-west-2 --instance-ids i-0nat
# then run `make` and choose Test (it waits up to 4 minutes for the replacement; run it again if that is not enough)
```

The new instance has a different ID but the same ENI and Elastic IP, and no route table changes are needed. Expect egress to be down for a few minutes in between.
