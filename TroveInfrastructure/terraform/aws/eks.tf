#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  service_cidr = "172.20.0.0/16"

  # IAM cannot restrict the instance types or capacity type of a managed node
  # group, so the configuration fixes them and the node group checks them.
  nodes = {
    instance_types = ["t3.large"]
    capacity_type  = "ON_DEMAND"
    desired_size   = 2
    min_size       = 2
    max_size       = 2
  }
}

data "aws_iam_policy_document" "cluster_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name                 = "${local.name}-cluster"
  assume_role_policy   = data.aws_iam_policy_document.cluster_trust.json
  permissions_boundary = local.permissions_boundary
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = local.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Managed add-ons below replace the self-managed defaults.
  bootstrap_self_managed_addons = false
  deletion_protection           = false
  enabled_cluster_log_types     = []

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

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

resource "aws_iam_openid_connect_provider" "cluster" {
  url            = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_eks_access_entry" "provisioning" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = local.provisioning_role_arn
}

resource "aws_eks_access_policy_association" "provisioning" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.provisioning.principal_arn
  policy_arn    = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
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
}

resource "aws_iam_role" "node" {
  name                 = "${local.name}-node"
  assume_role_policy   = data.aws_iam_policy_document.node_trust.json
  permissions_boundary = local.permissions_boundary
}

# The VPC CNI permissions belong to its own service account role.
resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset(["AmazonEKSWorkerNodePolicy", "AmazonEC2ContainerRegistryPullOnly"])

  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/${each.key}"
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
}

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.name}-nodes"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = aws_subnet.private[*].id
  version         = aws_eks_cluster.this.version

  # Amazon Linux 2023 ships containerd 2.x, which supports image volumes.
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = local.nodes.capacity_type
  instance_types = local.nodes.instance_types

  scaling_config {
    desired_size = local.nodes.desired_size
    min_size     = local.nodes.min_size
    max_size     = local.nodes.max_size
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  lifecycle {
    precondition {
      condition = (
        local.nodes.capacity_type == "ON_DEMAND" &&
        alltrue([for type in local.nodes.instance_types : can(regex("^(t3|t3a|m5|m6i|m7i)\\.(large|xlarge)$", type))]) &&
        local.nodes.max_size <= 3
      )
      error_message = "Nodes are on-demand amd64 general-purpose instances of at most xlarge size, and at most three."
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.before_nodes,
  ]
}

# Networking add-ons must run before nodes can become ready.
resource "aws_eks_addon" "before_nodes" {
  for_each = {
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
  }

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  service_account_role_arn    = each.value.role
  configuration_values        = each.value.configuration
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

resource "aws_eks_addon" "after_nodes" {
  for_each = {
    coredns = { role = null, configuration = null }
    aws-ebs-csi-driver = {
      role = aws_iam_role.workload["ebs-csi"].arn
      # Volumes the driver creates carry the deployment tags.
      configuration = jsonencode({ controller = { extraVolumeTags = local.tags } })
    }
  }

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
}

data "aws_network_interface" "api" {
  for_each = toset(data.aws_network_interfaces.api.ids)

  id = each.key
}
