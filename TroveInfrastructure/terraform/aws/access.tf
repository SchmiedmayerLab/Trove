#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# In the production setting the API has no public endpoint. Operators reach it
# through a Session Manager port forward via this instance, which accepts no
# inbound connections. It keeps no state, and an apply after a new Amazon
# Linux image is published replaces it with one on that image.

locals {
  public_api      = var.api_access == "development"
  session_manager = var.runtime_enabled && var.api_access == "production" ? 1 : 0
}

resource "aws_iam_role" "session_manager" {
  count = local.session_manager

  name                 = "${local.name}-session-manager"
  assume_role_policy   = data.aws_iam_policy_document.node_trust.json
  permissions_boundary = local.permissions_boundary
}

resource "aws_iam_role_policy_attachment" "session_manager" {
  count = local.session_manager

  role       = aws_iam_role.session_manager[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "session_manager" {
  count = local.session_manager

  name = "${local.name}-session-manager"
  role = aws_iam_role.session_manager[0].name
}

resource "aws_security_group" "session_manager" {
  count = local.session_manager

  name        = "${local.name}-session-manager"
  description = "Session Manager instance: no inbound, HTTPS outbound"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${local.name}-session-manager" }
}

resource "aws_vpc_security_group_egress_rule" "session_manager" {
  count = local.session_manager

  security_group_id = aws_security_group.session_manager[0].id
  description       = "Session Manager and the Kubernetes API"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "api_from_session_manager" {
  count = local.session_manager

  security_group_id            = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  description                  = "Kubernetes API from the Session Manager instance"
  referenced_security_group_id = aws_security_group.session_manager[0].id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

data "aws_ssm_parameter" "session_manager_ami" {
  count = local.session_manager

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "session_manager" {
  count = local.session_manager

  ami                         = data.aws_ssm_parameter.session_manager_ami[0].insecure_value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.private[0].id
  vpc_security_group_ids      = [aws_security_group.session_manager[0].id]
  iam_instance_profile        = aws_iam_instance_profile.session_manager[0].name
  associate_public_ip_address = false

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  credit_specification {
    cpu_credits = "standard"
  }

  volume_tags = merge(local.tags, { Name = "${local.name}-session-manager" })
  tags        = { Name = "${local.name}-session-manager" }

  depends_on = [aws_iam_role_policy_attachment.session_manager]
}
