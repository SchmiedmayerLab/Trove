#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

locals {
  vpc_cidr = "10.20.0.0/16"
  zones    = var.runtime_enabled ? slice(sort(data.aws_availability_zones.available.names), 0, 2) : []
  # Interface endpoints whose private addresses the network policies allow:
  # S3 and STS for the server and the backups, Secrets Manager for the
  # artifact copy, which records the keyring version.
  storage_endpoints = ["s3", "sts", "secretsmanager"]
}

resource "aws_vpc" "this" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = local.name }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_subnet" "public" {
  count = length(local.zones)

  vpc_id            = aws_vpc.this.id
  availability_zone = local.zones[count.index]
  cidr_block        = cidrsubnet(local.vpc_cidr, 8, count.index)

  tags = {
    Name                     = "${local.name}-public-${local.zones[count.index]}"
    "kubernetes.io/role/elb" = "1"
  }
}

# Nodes and pods share these subnets; the VPC CNI gives every pod a VPC address.
resource "aws_subnet" "private" {
  count = length(local.zones)

  vpc_id            = aws_vpc.this.id
  availability_zone = local.zones[count.index]
  cidr_block        = cidrsubnet(local.vpc_cidr, 3, count.index + 1)

  tags = {
    Name                              = "${local.name}-private-${local.zones[count.index]}"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = { Name = local.name }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = { Name = "${local.name}-public" }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_route_table_association" "public" {
  count = length(local.zones)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# One NAT gateway for both zones keeps the development cost down; a zone
# outage also interrupts egress from the other zone.
resource "aws_eip" "nat" {
  domain = "vpc"

  tags = { Name = "${local.name}-nat" }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_nat_gateway" "this" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id

  tags = { Name = local.name }

  depends_on = [aws_internet_gateway.this]

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.this.id
  }

  tags = { Name = "${local.name}-private" }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_route_table_association" "private" {
  count = length(local.zones)

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "endpoints" {
  name        = "${local.name}-endpoints"
  description = "HTTPS from the VPC to the interface endpoints"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${local.name}-endpoints" }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_vpc_security_group_ingress_rule" "endpoints" {
  security_group_id = aws_security_group.endpoints.id
  description       = "HTTPS from the VPC"
  cidr_ipv4         = local.vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443

  lifecycle {
    enabled = var.runtime_enabled
  }
}

# Regional S3, STS and Secrets Manager endpoints with private DNS, so the
# server and External Secrets reach them without the NAT gateway.
resource "aws_vpc_endpoint" "interface" {
  for_each = var.runtime_enabled ? toset(local.storage_endpoints) : toset([])

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${var.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true
  policy              = each.key == "s3" ? data.aws_iam_policy_document.s3_endpoint.json : null

  # S3 private DNS applies to all in-VPC traffic only with this setting cleared.
  dynamic "dns_options" {
    for_each = each.key == "s3" ? [true] : []
    content {
      private_dns_only_for_inbound_resolver_endpoint = false
    }
  }

  tags = { Name = "${local.name}-${each.key}" }
}

# With private DNS, requests in the VPC to the regional S3 names of this
# region use this endpoint, the nodes' included. Its policy admits only the
# deployment's buckets and the bucket from which nodes download the layers of
# images in Amazon ECR, such as those of the EKS add-ons; a request to another
# bucket fails with 403 AccessDenied. Other names leave through the NAT
# gateway, so the limit holds for pods whose NetworkPolicies admit only the
# endpoint addresses.
data "aws_iam_policy_document" "s3_endpoint" {
  statement {
    sid       = "DeploymentBuckets"
    actions   = ["s3:*"]
    resources = flatten([for bucket in [aws_s3_bucket.artifacts, aws_s3_bucket.backups, aws_s3_bucket.recovery_journal] : [bucket.arn, "${bucket.arn}/*"]])

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  statement {
    sid       = "ImageLayers"
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::prod-${var.region}-starport-layer-bucket/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

# One endpoint interface per subnet; their addresses go into the network
# policies.
data "aws_network_interface" "storage_endpoint" {
  for_each = {
    for pair in setproduct(local.storage_endpoints, range(length(local.zones))) :
    "${pair[0]}-${pair[1]}" => { service = pair[0], subnet = pair[1] }
  }

  filter {
    name   = "description"
    values = ["VPC Endpoint Interface ${aws_vpc_endpoint.interface[each.value.service].id}"]
  }

  filter {
    name   = "subnet-id"
    values = [aws_subnet.private[each.value.subnet].id]
  }
}

# One address per public subnet for the Network Load Balancer that the AWS
# Load Balancer Controller creates for Traefik.
resource "aws_eip" "load_balancer" {
  count = length(local.zones)

  domain = "vpc"

  tags = { Name = "${local.name}-load-balancer-${local.zones[count.index]}" }
}
