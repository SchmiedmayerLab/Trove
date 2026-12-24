#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  service_cidr = "172.20.0.0/16"
}

data "aws_iam_policy_document" "cluster_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_iam_role" "cluster" {
  name                 = "${local.name}-cluster"
  assume_role_policy   = data.aws_iam_policy_document.cluster_trust.json
  permissions_boundary = local.permissions_boundary

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"

  lifecycle {
    enabled = var.runtime_enabled
  }
}

# The production setting records who used the API; the development setting
# keeps no control plane logs.
locals {
  control_plane_logs = var.api_access == "production" ? ["audit", "authenticator"] : []
}

# EKS writes to this group; creating it here sets the retention and lets
# destroy remove it after the cluster. It exists in both settings: OpenTofu
# deletes a removed dependency before it updates the cluster, so a group that
# only the production setting had would be deleted while EKS still writes to
# it during the cluster update, and EKS would create it again outside the state.
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${local.name}/cluster"
  retention_in_days = 7

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_eks_cluster" "this" {
  name     = local.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Managed add-ons below replace the self-managed defaults.
  bootstrap_self_managed_addons = false
  deletion_protection           = false
  enabled_cluster_log_types     = local.control_plane_logs

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  # The account setup denies cluster creation without standard support and
  # any provisioned control plane tier.
  upgrade_policy {
    support_type = "STANDARD"
  }

  control_plane_scaling_config {
    tier = "standard"
  }

  kubernetes_network_config {
    ip_family         = "ipv4"
    service_ipv4_cidr = local.service_cidr
  }

  vpc_config {
    subnet_ids = aws_subnet.private[*].id
    # Private access in both settings: nodes, pods and the deployment
    # function in the private subnets use it.
    endpoint_private_access = true
    endpoint_public_access  = local.public_api
    public_access_cidrs     = local.public_api ? var.api_allowed_cidrs : null
  }

  depends_on = [aws_iam_role_policy_attachment.cluster, aws_cloudwatch_log_group.cluster]

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_iam_openid_connect_provider" "cluster" {
  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_eks_access_entry" "provisioning" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = local.provisioning_role_arn

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_eks_access_policy_association" "provisioning" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.provisioning.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

data "aws_iam_policy_document" "node_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_iam_role" "node" {
  name                 = "${local.name}-node"
  assume_role_policy   = data.aws_iam_policy_document.node_trust.json
  permissions_boundary = local.permissions_boundary

  lifecycle {
    enabled = var.runtime_enabled
  }
}

# The VPC CNI permissions belong to its own service account role.
resource "aws_iam_role_policy_attachment" "node" {
  for_each = var.runtime_enabled ? toset(["AmazonEKSWorkerNodePolicy", "AmazonEC2ContainerRegistryPullOnly"]) : toset([])

  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_launch_template" "nodes" {
  name                   = "${local.name}-nodes"
  update_default_version = true

  # Pods cannot reach instance metadata, and with it the node role, through
  # one more network hop. Host-network pods such as the VPC CNI still can.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  # Default tags reach the template, not the instances it launches.
  dynamic "tag_specifications" {
    for_each = toset(["instance", "volume", "network-interface"])
    content {
      resource_type = tag_specifications.key
      tags          = merge(local.tags, { Name = "${local.name}-node" })
    }
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.name}-nodes"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = aws_subnet.private[*].id
  version         = aws_eks_cluster.this.version

  # Amazon Linux 2023 ships containerd 2.x, which supports image volumes.
  ami_type = "AL2023_x86_64_STANDARD"

  # IAM cannot restrict the instance types or capacity type of a managed node
  # group, so they are fixed here and checked against what EKS reports.
  capacity_type  = "ON_DEMAND"
  instance_types = ["t3.large"]

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 2
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  lifecycle {
    enabled = var.runtime_enabled
    postcondition {
      condition     = self.capacity_type == "ON_DEMAND" && self.instance_types == tolist(["t3.large"]) && self.scaling_config[0].max_size == 2
      error_message = "The node group runs at most two on-demand t3.large instances."
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.before_nodes,
  ]
}

# Networking add-ons must run before nodes can become ready.
resource "aws_eks_addon" "before_nodes" {
  for_each = var.runtime_enabled ? {
    vpc-cni = {
      role = aws_iam_role.workload["vpc-cni"].arn
      # Calico enforces NetworkPolicy; the native VPC CNI engine stays off.
      # Calico reads pod addresses from the annotation the VPC CNI writes.
      configuration = jsonencode({
        enableNetworkPolicy = "false"
        env                 = { ANNOTATE_POD_IP = "true" }
      })
    }
    kube-proxy = { role = null, configuration = null }
  } : {}

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  service_account_role_arn    = each.value.role
  configuration_values        = each.value.configuration
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

resource "aws_eks_addon" "after_nodes" {
  for_each = var.runtime_enabled ? {
    coredns = { role = null, configuration = null }
    aws-ebs-csi-driver = {
      role = aws_iam_role.workload["ebs-csi"].arn
      # Volumes the driver creates carry the deployment tags.
      configuration = jsonencode({ controller = { extraVolumeTags = local.tags } })
    }
  } : {}

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  service_account_role_arn    = each.value.role
  configuration_values        = each.value.configuration
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.this]
}

# EKS places its private API interfaces in the cluster subnets and may
# replace them. The lookup uses only known values, so the addresses appear
# from the first plan after the cluster exists.
data "aws_network_interfaces" "api" {
  filter {
    name   = "description"
    values = ["Amazon EKS ${local.name}"]
  }

  filter {
    name   = "status"
    values = ["in-use"]
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

data "aws_network_interface" "api" {
  for_each = var.runtime_enabled ? toset(data.aws_network_interfaces.api.ids) : toset([])

  id = each.key
}
