data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

data "aws_subnet" "selected" {
  for_each = toset(var.subnet_ids)

  id = each.value
}

locals {
  selected_availability_zones = distinct([
    for subnet in values(data.aws_subnet.selected) : subnet.availability_zone
  ])
}

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb-sg"
  description = "Allow public HTTP traffic to the application load balancer"
  vpc_id      = var.vpc_id

  tags = merge(
    { Name = "${var.name_prefix}-alb-sg" },
    var.tags,
  )
}

resource "aws_security_group_rule" "alb_http_ingress" {
  type              = "ingress"
  from_port         = 80
  to_port           = 80
  protocol          = "tcp"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Public HTTP access to the ALB"
  security_group_id = aws_security_group.alb.id
}

resource "aws_security_group_rule" "alb_egress" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Allow outbound traffic from the ALB"
  security_group_id = aws_security_group.alb.id
}

resource "aws_security_group" "instance" {
  name        = "${var.name_prefix}-instance-sg"
  description = "Allow SSH and ALB health-checked HTTP traffic to web instances"
  vpc_id      = var.vpc_id

  tags = merge(
    { Name = "${var.name_prefix}-instance-sg" },
    var.tags,
  )
}

resource "aws_security_group_rule" "instance_ssh_ingress" {
  for_each = toset(var.ssh_cidr_blocks)

  type              = "ingress"
  from_port         = 22
  to_port           = 22
  protocol          = "tcp"
  cidr_blocks       = [each.value]
  description       = "SSH access"
  security_group_id = aws_security_group.instance.id
}

resource "aws_security_group_rule" "instance_http_from_alb" {
  type                     = "ingress"
  from_port                = 80
  to_port                  = 80
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.alb.id
  description              = "HTTP traffic from the ALB"
  security_group_id        = aws_security_group.instance.id
}

resource "aws_security_group_rule" "instance_egress" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Allow outbound traffic from the web instances"
  security_group_id = aws_security_group.instance.id
}

resource "aws_instance" "web" {
  count = 2

  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_ids[count.index % length(var.subnet_ids)]
  associate_public_ip_address = true
  key_name                    = var.key_name

  user_data = <<-EOT
    #!/bin/bash
    set -e
    apt-get update -y
    apt-get install -y nginx

    TOKEN=$(curl -fsS -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
    INSTANCE_ID=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
    PRIVATE_IP=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)
    PUBLIC_IP=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)
    AVAILABILITY_ZONE=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)
    HOSTNAME=$(hostname)

    cat > /var/www/html/index.html <<HTML
    <!doctype html>
    <html lang="en">
      <head><meta charset="utf-8"><title>ALB web instance</title></head>
      <body>
        <h1>Response from $HOSTNAME</h1>
        <ul>
          <li>Instance ID: $INSTANCE_ID</li>
          <li>Hostname: $HOSTNAME</li>
          <li>Private IP: $PRIVATE_IP</li>
          <li>Public IP: $PUBLIC_IP</li>
          <li>Availability Zone: $AVAILABILITY_ZONE</li>
        </ul>
      </body>
    </html>
    HTML

    systemctl enable --now nginx
  EOT

  user_data_replace_on_change = true

  root_block_device {
    volume_size = var.root_volume_size
    volume_type = "gp3"
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  vpc_security_group_ids = [aws_security_group.instance.id]

  tags = merge(
    { Name = "${var.name_prefix}-web-${count.index + 1}" },
    var.tags,
  )
}

resource "aws_lb" "this" {
  name               = "${var.name_prefix}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.subnet_ids

  lifecycle {
    precondition {
      condition = (
        length(local.selected_availability_zones) >= 2 &&
        alltrue([
          for subnet in values(data.aws_subnet.selected) : subnet.vpc_id == var.vpc_id
        ])
      )
      error_message = "The ALB requires subnets from the given VPC in at least two Availability Zones."
    }
  }

  tags = merge(
    { Name = "${var.name_prefix}-alb" },
    var.tags,
  )
}

resource "aws_lb_target_group" "web" {
  name        = "${var.name_prefix}-web-tg"
  port        = 80
  protocol    = "HTTP"
  target_type = "instance"
  vpc_id      = var.vpc_id

  health_check {
    enabled             = true
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200-399"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = merge(
    { Name = "${var.name_prefix}-web-tg" },
    var.tags,
  )
}

resource "aws_lb_target_group_attachment" "web" {
  for_each = {
    for index, instance in aws_instance.web : tostring(index) => instance.id
  }

  target_group_arn = aws_lb_target_group.web.arn
  target_id        = each.value
  port             = 80
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
