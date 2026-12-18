provider "aws" {
  region = var.region
}

# DNS is optional, but OpenTofu configures every provider the configuration
# declares, even when all of its resources have count 0, and the Cloudflare
# provider refuses to configure without a credential. Without a real token it
# gets a syntactically valid placeholder: configuring the provider makes no API
# call, and the records below refuse (precondition) to be created without the
# real token. AWS-only users need no Cloudflare token at all.
provider "cloudflare" {
  api_token = coalesce(var.cloudflare_api_token, "0000000000000000000000000000000000000000")
}

locals {
  dns_records = var.cloudflare_zone_id == null ? {} : {
    for k, v in { portal = var.portal_hostname, api = var.api_hostname } : k => v if v != null
  }
}

# Latest official Debian 13 (trixie) amd64 AMI, published by the Debian
# cloud team's AWS account.
data "aws_ami" "debian" {
  count       = var.ami == null ? 1 : 0
  most_recent = true
  owners      = ["136693071363"]

  filter {
    name   = "name"
    values = ["debian-13-amd64-*"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

data "aws_subnet" "host" {
  id = var.subnet_id
}

resource "aws_security_group" "host" {
  name_prefix = "${var.name}-"
  description = "Hadron host ${var.name}: SSH from ssh_cidrs, HTTP/HTTPS from web_cidrs"
  vpc_id      = var.vpc_id

  tags = {
    Name = var.name
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each = toset(var.ssh_cidrs)

  security_group_id = aws_security_group.host.id
  description       = "SSH"
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "web" {
  for_each = {
    for pair in setproduct([80, 443], var.web_cidrs) : "${pair[0]}-${pair[1]}" => {
      port = pair[0]
      cidr = pair[1]
    }
  }

  security_group_id = aws_security_group.host.id
  description       = each.value.port == 80 ? "HTTP" : "HTTPS"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  cidr_ipv4         = each.value.cidr
}

resource "aws_vpc_security_group_egress_rule" "all_ipv4" {
  security_group_id = aws_security_group.host.id
  description       = "All egress"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "all_ipv6" {
  security_group_id = aws_security_group.host.id
  description       = "All egress"
  ip_protocol       = "-1"
  cidr_ipv6         = "::/0"
}

resource "aws_instance" "host" {
  ami                         = var.ami != null ? var.ami : data.aws_ami.debian[0].id
  instance_type               = var.instance_type
  key_name                    = var.key_name
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.host.id]
  associate_public_ip_address = true
  iam_instance_profile        = var.iam_instance_profile
  disable_api_termination     = var.disable_api_termination

  user_data = templatefile("${path.module}/cloud-init.yaml", {
    hostname      = var.name
    swap_size_gib = var.swap_size_gib
  })

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    encrypted             = true
    delete_on_termination = true

    tags = {
      Name = var.name
    }
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
    # One hop: a container on the host cannot reach the instance profile's
    # credentials through the metadata service (some AMIs default to 2).
    http_put_response_hop_limit = 1
  }

  tags = {
    Name = var.name
  }

  lifecycle {
    # A newer Debian AMI, or an edit to cloud-init.yaml, must not replace or
    # stop a running host: cloud-init runs on first boot only, and the AMI
    # lookup moves whenever Debian publishes. Rebuild deliberately with
    # `tofu apply -replace=aws_instance.host` (termination protection off).
    ignore_changes = [ami, user_data]

    precondition {
      condition     = data.aws_subnet.host.vpc_id == var.vpc_id
      error_message = "subnet_id is not in vpc_id."
    }
  }
}

# Fixed public address that survives stop/start.
resource "aws_eip" "host" {
  domain = "vpc"

  tags = {
    Name = var.name
  }
}

resource "aws_eip_association" "host" {
  instance_id   = aws_instance.host.id
  allocation_id = aws_eip.host.id
}

# Optional: let the host reach an existing RDS PostgreSQL. Adds this one rule
# to the RDS security group and changes nothing else about the RDS.
resource "aws_vpc_security_group_ingress_rule" "rds" {
  count = var.rds_security_group_id == null ? 0 : 1

  security_group_id            = var.rds_security_group_id
  description                  = var.name
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.host.id
}

# Optional Cloudflare DNS for the portal and the API.
resource "cloudflare_record" "host" {
  for_each = local.dns_records

  zone_id = var.cloudflare_zone_id
  name    = each.value
  content = aws_eip.host.public_ip
  type    = "A"
  ttl     = 1 # automatic
  proxied = var.cloudflare_proxied
  comment = "${each.key} on ${var.name}"

  lifecycle {
    precondition {
      condition     = var.cloudflare_api_token != null
      error_message = "cloudflare_zone_id is set but cloudflare_api_token is not (export TF_VAR_cloudflare_api_token)."
    }
  }
}

# A proxied origin that stays open to the whole internet can be reached
# directly, around the proxy's protections. Warn (checks never block).
check "proxied_origin_open" {
  assert {
    condition     = !(var.cloudflare_zone_id != null && var.cloudflare_proxied && contains(var.web_cidrs, "0.0.0.0/0"))
    error_message = "DNS is proxied through Cloudflare but web_cidrs allows 0.0.0.0/0: the host is reachable directly. Restrict web_cidrs to Cloudflare's IPv4 ranges (https://www.cloudflare.com/ips-v4)."
  }
}
