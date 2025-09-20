terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.55" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

provider "aws" { region = var.region }

# -----------------------------
# VPC, Subnets, IGW, NAT (per-AZ for resilience)
# -----------------------------
locals {
  azs  = var.azs
  # First N subnets -> public, next N -> private (deterministic)
  public_cidrs  = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i) }
  private_cidrs = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i + length(local.azs)) }
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags = { Name = "${var.name}-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.this.id
  tags = { Name = "${var.name}-igw" }
}

# Public subnets (+ RT, default route via IGW)
resource "aws_subnet" "public" {
  for_each                = local.public_cidrs
  vpc_id                  = aws_vpc.this.id
  availability_zone       = each.key
  cidr_block              = each.value
  map_public_ip_on_launch = true
  tags = { Name = "${var.name}-public-${each.key}", Tier = "public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.name}-rt-public" }
}
resource "aws_route" "public_default" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.igw.id
}
resource "aws_route_table_association" "public_assoc" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# NAT per AZ + Private subnets (+ RT, default via same-AZ NAT)
resource "aws_eip" "nat" {
  for_each = aws_subnet.public
  domain   = "vpc"
  tags     = { Name = "${var.name}-eip-${each.key}" }
}
resource "aws_nat_gateway" "nat" {
  for_each      = aws_subnet.public
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = each.value.id
  tags          = { Name = "${var.name}-nat-${each.key}" }
  depends_on    = [aws_internet_gateway.igw]
}

resource "aws_subnet" "private" {
  for_each          = local.private_cidrs
  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value
  tags = { Name = "${var.name}-private-${each.key}", Tier = "private" }
}

resource "aws_route_table" "private" {
  for_each = aws_subnet.private
  vpc_id   = aws_vpc.this.id
  tags     = { Name = "${var.name}-rt-private-${each.key}" }
}
resource "aws_route" "private_default" {
  for_each               = aws_route_table.private
  route_table_id         = each.value.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat[each.key].id
}
resource "aws_route_table_association" "private_assoc" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

# -----------------------------
# Security Groups (tiered)
# -----------------------------
resource "aws_security_group" "alb_sg" {
  name   = "${var.name}-alb-sg"
  vpc_id = aws_vpc.this.id
  ingress { 
    description = "HTTP"
    from_port = 80
    to_port = 80
    protocol = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"] 
    }
  egress  { 
    from_port = 0
    to_port = 0
    protocol = "-1"
    cidr_blocks = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
  tags = { Name = "${var.name}-alb-sg" }
}

resource "aws_security_group" "web_sg" {
  name   = "${var.name}-web-sg"
  vpc_id = aws_vpc.this.id
  ingress { 
    description="HTTP from ALB" 
    from_port=80
    to_port=80
    protocol="tcp"
    security_groups=[aws_security_group.alb_sg.id]
  }
  egress  { 
    from_port=0
    to_port=0
    protocol="-1"
    cidr_blocks=["0.0.0.0/0"]
    ipv6_cidr_blocks=["::/0"]
  }
  tags = { Name = "${var.name}-web-sg" }
}

resource "aws_security_group" "app_sg" {
  name   = "${var.name}-app-sg"
  vpc_id = aws_vpc.this.id
  ingress { 
    description="App from web tier"
    from_port=8080
    to_port=8080
    protocol="tcp"
    security_groups=[aws_security_group.web_sg.id]
  }
  egress  { 
    from_port=0
    to_port=0
    protocol="-1"
    cidr_blocks=["0.0.0.0/0"]
    ipv6_cidr_blocks=["::/0"]
  }
  tags = { Name = "${var.name}-app-sg" }
}

# -----------------------------
# ALB + TG + Listener (public)
# -----------------------------
resource "aws_lb" "alb" {
  name               = "${var.name}-alb"
  load_balancer_type = "application"
  subnets            = [for s in aws_subnet.public : s.id]
  security_groups    = [aws_security_group.alb_sg.id]
  idle_timeout       = 60
  tags = { Name = "${var.name}-alb" }
}
resource "aws_lb_target_group" "web_tg" {
  name     = "${var.name}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.this.id
  health_check { 
    path="/"
    matcher="200-399"
    interval=15
    timeout=5
    healthy_threshold=2
    unhealthy_threshold=2
  }
  tags = { Name = "${var.name}-tg" }
}
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.alb.arn
  port = 80
  protocol = "HTTP"
  default_action { 
    type="forward"
    target_group_arn = aws_lb_target_group.web_tg.arn
  }
}

# -----------------------------
# AMI
# -----------------------------
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter { 
    name="name"
    values=["al2023-ami-*-x86_64"] 
  } 
}

# -----------------------------
# Private app instance (Flask on :8080)
# -----------------------------
resource "aws_instance" "app" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.app_instance_type
  subnet_id                   = element([for s in aws_subnet.private : s.id], 0)
  vpc_security_group_ids      = [aws_security_group.app_sg.id]
  associate_public_ip_address = false
  user_data                   = file("${path.module}/user_data_app.sh")

  root_block_device { 
    volume_size = 40
    volume_type = "gp3"
    delete_on_termination = true 
    }
  metadata_options { 
    http_tokens = "required" 
    }

  tags = { Name = "${var.name}-app" }
}

# -----------------------------
# Web tier (ASG in PUBLIC subnets) + LT
# -----------------------------
resource "aws_launch_template" "web" {
  name_prefix   = "${var.name}-lt-"
  image_id      = data.aws_ami.al2023.id
  instance_type = var.web_instance_type
  vpc_security_group_ids = [aws_security_group.web_sg.id]

  user_data = base64encode(templatefile("${path.module}/user_data_web.sh", {
    app_url = "http://${aws_instance.app.private_ip}:8080"
  }))

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs { 
      volume_size = 40
      volume_type = "gp3"
      delete_on_termination = true
    }
  }
  metadata_options { http_tokens = "required" }

  tag_specifications {
    resource_type = "instance"
    tags = { Name = "${var.name}-web" }
  }
}

resource "aws_autoscaling_group" "web_asg" {
  name                = "${var.name}-web-asg"
  min_size            = var.web_asg_min
  desired_capacity    = var.web_asg_desired
  max_size            = var.web_asg_max
  vpc_zone_identifier = [for s in aws_subnet.public : s.id]
  health_check_type   = "EC2"
  target_group_arns   = [aws_lb_target_group.web_tg.arn]

  launch_template { 
    id = aws_launch_template.web.id
    version = "$Latest"
  }

  tag { 
    key = "Name" 
    value = "${var.name}-web"
    propagate_at_launch = true 
  }
}

resource "aws_autoscaling_policy" "cpu_target" {
  name                   = "${var.name}-cpu-tt"
  autoscaling_group_name = aws_autoscaling_group.web_asg.name
  policy_type            = "TargetTrackingScaling"
  target_tracking_configuration {
    predefined_metric_specification { predefined_metric_type = "ASGAverageCPUUtilization" }
    target_value = 50
  }
}

# -----------------------------
# Backup endpoint (for Route53 failover)
# -----------------------------
resource "aws_security_group" "backup_sg" {
  name = "${var.name}-backup-sg"
  vpc_id = aws_vpc.this.id
  ingress { 
    from_port=80
    to_port=80
    protocol="tcp"
    cidr_blocks=["0.0.0.0/0"]
    ipv6_cidr_blocks=["::/0"]
  }
  egress  { 
    from_port=0
    to_port=0
    protocol="-1"
    cidr_blocks=["0.0.0.0/0"]
    ipv6_cidr_blocks=["::/0"]
  }
}
resource "aws_instance" "backup" {
  ami = data.aws_ami.al2023.id
  instance_type = var.backup_instance_type
  subnet_id     = element([for s in aws_subnet.public : s.id], 1)
  vpc_security_group_ids = [aws_security_group.backup_sg.id]
  associate_public_ip_address = true
  user_data = <<-EOT
    #!/bin/bash
    set -eux
    dnf -y install nginx
    systemctl enable --now nginx
    echo "<h1>Failover endpoint (backup)</h1>" > /usr/share/nginx/html/index.html
  EOT
  metadata_options { http_tokens = "required" }
  tags = { Name="${var.name}-backup" }
}

# -----------------------------
# Route 53: health check + DNS failover (PRIMARY -> ALB, SECONDARY -> backup)
# -----------------------------
# data "aws_route53_zone" "zone" { zone_id = var.route53_zone_id }

resource "aws_route53_health_check" "alb_hc" {
  fqdn              = aws_lb.alb.dns_name
  port              = 80
  type              = "HTTP"
  resource_path     = "/"
  failure_threshold = 3
  request_interval  = 30
  tags = { Name = "${var.name}-alb-health" }
}

# Primary record (CNAME to ALB DNS) with health check
# resource "aws_route53_record" "app_primary" {
#   zone_id = data.aws_route53_zone.zone.zone_id
#   name    = var.app_domain_name        # e.g., "app.example.com"
#   type    = "CNAME"
#   set_identifier = "primary"
#   failover_routing_policy { type = "PRIMARY" }
#   health_check_id = aws_route53_health_check.alb_hc.id
#   records = [aws_lb.alb.dns_name]
#   ttl     = 60
# }

# Secondary record (CNAME to backup instance public DNS)
# resource "aws_route53_record" "app_secondary" {
#   zone_id = data.aws_route53_zone.zone.zone_id
#   name    = var.app_domain_name
#   type    = "CNAME"
#   set_identifier = "secondary"
#   failover_routing_policy { type = "SECONDARY" }
#   records = [aws_instance.backup.public_dns]
#   ttl     = 60
# }

# -----------------------------
# CloudWatch: ALB 5xx + "unusual network activity" via VPC Flow Logs (REJECTs)
# -----------------------------
resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  alarm_name          = "${var.name}-alb-5xx"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 5
  metric_name         = "HTTPCode_Target_5XX_Count"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Sum"
  treat_missing_data  = "notBreaching"
  dimensions = { LoadBalancer = aws_lb.alb.arn_suffix }
  alarm_description = "ALB 5xx elevated"
}

resource "aws_cloudwatch_log_group" "vpc_flow" { 
  name = "/vpc/${var.name}/flow-logs"
  retention_in_days = 14 
  }

resource "aws_iam_role" "flowlogs" {
  name = "${var.name}-flowlogs-role"
  assume_role_policy = jsonencode({
    Version="2012-10-17",
    Statement=[{Effect="Allow", Principal={Service="vpc-flow-logs.amazonaws.com"}, Action="sts:AssumeRole"}]
  })
}
resource "aws_iam_role_policy" "flowlogs" {
  name = "${var.name}-flowlogs-policy"
  role = aws_iam_role.flowlogs.id
  policy = jsonencode({
    Version="2012-10-17",
    Statement=[{
      Effect="Allow",
      Action=["logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogGroups","logs:DescribeLogStreams"],
      Resource="*"
    }]
  })
}

resource "aws_flow_log" "vpc" {
  log_destination_type = "cloud-watch-logs"
  log_group_name       = aws_cloudwatch_log_group.vpc_flow.name
  iam_role_arn         = aws_iam_role.flowlogs.arn
  traffic_type         = "ALL"
  vpc_id               = aws_vpc.this.id
}

# Metric filter: count 'REJECT' entries from flow logs
resource "aws_cloudwatch_log_metric_filter" "rejects" {
  name           = "${var.name}-vpc-rejects"
  log_group_name = aws_cloudwatch_log_group.vpc_flow.name
  pattern        = "[version, account, interface, srcaddr, dstaddr, srcport, dstport, protocol, packets, bytes, start, end, action = \"REJECT\", logstatus]"
  metric_transformation {
    name      = "VpcRejectedPackets"
    namespace = "Custom/VPC"
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "rejects_alarm" {
  alarm_name          = "${var.name}-vpc-rejects"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 10
  metric_name         = aws_cloudwatch_log_metric_filter.rejects.metric_transformation[0].name
  namespace           = aws_cloudwatch_log_metric_filter.rejects.metric_transformation[0].namespace
  period              = 300
  statistic           = "Sum"
  alarm_description   = "Unusual network activity: VPC Flow Logs REJECT spikes"
  treat_missing_data  = "notBreaching"
}
