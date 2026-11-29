# HMP621 — Terraform AWS Demo

Terraform configuration for an Ubuntu EC2 demo server and a separate
internet-facing Application Load Balancer (ALB) with an auto scaling group of
Ubuntu web instances (min 2, max 4) in `eu-north-1`.

## Structure

```text
.
├── main.tf                  # Provider, default VPC lookup, module calls
├── variables.tf             # Root inputs
├── outputs.tf               # Demo server and ALB outputs
├── terraform.tfvars         # Non-secret values (gitignored)
├── secrets.auto.tfvars      # AWS credentials (gitignored; never commit)
└── modules/
    ├── demo-server/         # Existing EC2 demo server
    └── alb-web/             # ALB, listener, target group, launch template, ASG
```

## ALB web module

The root configuration finds the default VPC and its default subnets, then
passes them to `modules/alb-web`. The module creates:

- An internet-facing ALB with an HTTP listener on port 80.
- An HTTP target group with a `/` health check; web instances are registered
  automatically by the auto scaling group.
- A launch template plus an auto scaling group (min 2 / max 4, desired 2)
  running Ubuntu 26.04 web servers with Nginx. A target tracking policy keeps
  average CPU at 10% (instance warmup 300s) and an instance refresh rolls out
  launch template changes.
- A page showing the responding instance's ID, hostname, private/public IPs,
  and Availability Zone. Instance metadata is queried using IMDSv2.
- Separate security groups: public HTTP to the ALB; HTTP to instances only
  from the ALB; SSH to instances from `alb_ssh_cidr_blocks`.

The ALB subnets must be public subnets in at least two Availability Zones.
The EC2 instances use the existing `aws_key_name` key pair from the root
configuration. Their SSH security group defaults to `0.0.0.0/0` to match the
existing demo module; restrict it to your IP for safer access.

Example `terraform.tfvars` override:

```hcl
alb_ssh_cidr_blocks = ["203.0.113.10/32"]
```

Replace the example address with your public IP in CIDR notation.

## Prerequisites

- Terraform >= 1.5.0
- An AWS account and credentials configured in the ignored
  `secrets.auto.tfvars` file (see `secrets.tfvars.example`)
- An existing EC2 key pair matching `aws_key_name` in `eu-north-1`
- A default VPC with default subnets in at least two Availability Zones

## Example: plan and launch only the ALB module

Run these commands from the repository root in PowerShell:

```powershell
terraform fmt -recursive
terraform init
terraform validate
terraform plan "-target=module.alb_web"
```

Review the plan. After approving it, launch the module:

```powershell
terraform apply "-target=module.alb_web"
```

The targeted commands are for deploying only the ALB module. For normal
changes to the whole configuration, use `terraform plan` and apply only after
reviewing and approving the plan.

## Outputs

After deployment, the root outputs include:

- `alb_url` — open this URL to see which instance responded.
- `alb_dns_name` — public DNS name of the ALB.
- `alb_asg_name` — name of the auto scaling group serving the ALB.

For example:

```powershell
terraform output alb_url
```

Refreshing the page may show a different instance, depending on ALB routing.

## Costs and security

- The ALB and 2-4 EC2 instances incur AWS charges while running.
- The ALB accepts HTTP from the internet; this example does not configure HTTPS
  or a TLS certificate.
- SSH defaults to open internet access for compatibility with the existing
  module. Restrict `alb_ssh_cidr_blocks` before deployment when possible.
- EC2 HTTP is reachable through the ALB only.
- IMDSv2 is required on the EC2 instances.
- Never commit `secrets.auto.tfvars` or real credentials.
