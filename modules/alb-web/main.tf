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

resource "aws_launch_template" "web" {
  name_prefix   = "${var.name_prefix}-web-"
  image_id      = data.aws_ami.ubuntu.id
  instance_type = var.instance_type
  key_name      = var.key_name

  user_data = base64encode(<<-EOT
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
  )

  update_default_version = true

  block_device_mappings {
    device_name = data.aws_ami.ubuntu.root_device_name

    ebs {
      volume_size = var.root_volume_size
      volume_type = "gp3"
    }
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    security_groups             = [aws_security_group.instance.id]
  }

  tag_specifications {
    resource_type = "instance"

    tags = merge(
      { Name = "${var.name_prefix}-web" },
      var.tags,
    )
  }

  tag_specifications {
    resource_type = "volume"

    tags = merge(
      { Name = "${var.name_prefix}-web" },
      var.tags,
    )
  }

  tags = merge(
    { Name = "${var.name_prefix}-web" },
    var.tags,
  )
}

resource "aws_autoscaling_group" "web" {
  name = "${var.name_prefix}-web-asg"

  min_size                  = var.asg_min_size
  max_size                  = var.asg_max_size
  desired_capacity          = var.asg_desired_capacity
  vpc_zone_identifier       = var.subnet_ids
  target_group_arns         = [aws_lb_target_group.web.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 300

  launch_template {
    id      = aws_launch_template.web.id
    version = aws_launch_template.web.latest_version
  }

  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 50
      instance_warmup       = 300
    }
  }

  dynamic "tag" {
    for_each = merge({ Name = "${var.name_prefix}-web" }, var.tags)

    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  lifecycle {
    precondition {
      condition = (
        var.asg_min_size <= var.asg_desired_capacity &&
        var.asg_desired_capacity <= var.asg_max_size
      )
      error_message = "asg_desired_capacity must be between asg_min_size and asg_max_size."
    }
  }

  depends_on = [aws_lb_listener.http]
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "${var.name_prefix}-web-cpu"
  autoscaling_group_name = aws_autoscaling_group.web.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }

    target_value = var.asg_cpu_target
  }

  estimated_instance_warmup = 300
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

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
