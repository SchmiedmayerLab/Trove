#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The deployment function that the GitHub deployment role of the account setup
# may invoke. It runs ../../tools/deploy_function.py in the private subnets,
# reaches the Kubernetes API through its private endpoint and the container
# registry through the NAT gateway. Its access entry places it in a Kubernetes
# group that ../aws-cluster allows to get and patch the root Application and
# nothing else.
#
# The spend limit blocks deployments by setting the function's reserved
# concurrency to zero, and the account setup removes it again. The
# provisioning role may not change it, so this configuration never sets it.

locals {
  deploy_function = "${local.name}-deploy"
  # Bound to a Role in the argocd namespace by ../aws-cluster.
  deployment_group = "trove-deployment"
}

data "archive_file" "deploy_function" {
  type        = "zip"
  output_path = "${path.module}/.terraform/deploy-function.zip"

  source {
    filename = "deploy_function.py"
    content  = file("${path.module}/../../tools/deploy_function.py")
  }

  source {
    filename = "set_aws_revision.py"
    content  = file("${path.module}/../../tools/set_aws_revision.py")
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

data "aws_iam_policy_document" "deploy_function_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_iam_role" "deploy_function" {
  name                 = "${local.name}-deploy"
  assume_role_policy   = data.aws_iam_policy_document.deploy_function_trust.json
  permissions_boundary = local.permissions_boundary

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_cloudwatch_log_group" "deploy_function" {
  name              = "/aws/lambda/${local.deploy_function}"
  retention_in_days = 30

  lifecycle {
    enabled = var.runtime_enabled
  }
}

# Logging and the network interfaces of a function in a VPC. The Kubernetes
# token is a presigned GetCallerIdentity request, which needs no permission
# and no network access from the function.
resource "aws_iam_role_policy" "deploy_function" {
  name = "logging-and-network"
  role = aws_iam_role.deploy_function.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.deploy_function.arn}:*"
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces", "ec2:DescribeSubnets",
          "ec2:DeleteNetworkInterface", "ec2:AssignPrivateIpAddresses", "ec2:UnassignPrivateIpAddresses",
        ]
        Resource = "*"
      },
    ]
  })

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_security_group" "deploy_function" {
  name        = local.deploy_function
  description = "Deployment function: no inbound, HTTPS outbound"
  vpc_id      = aws_vpc.this.id

  tags = { Name = local.deploy_function }

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_vpc_security_group_egress_rule" "deploy_function" {
  security_group_id = aws_security_group.deploy_function.id
  description       = "Kubernetes API, and the container registry through the NAT gateway"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_vpc_security_group_ingress_rule" "api_from_deploy_function" {
  security_group_id            = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  description                  = "Kubernetes API from the deployment function"
  referenced_security_group_id = aws_security_group.deploy_function.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443

  lifecycle {
    enabled = var.runtime_enabled
  }
}

resource "aws_lambda_function" "deploy" {
  function_name    = local.deploy_function
  description      = "Sets a published commit and its image digests on the root Application."
  role             = aws_iam_role.deploy_function.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "deploy_function.handler"
  filename         = data.archive_file.deploy_function.output_path
  source_code_hash = data.archive_file.deploy_function.output_base64sha256
  memory_size      = 256
  # The registry checks, the patch and up to 150 seconds of waiting for the
  # sync, below the four idle minutes after which the GitHub runner's network
  # drops the synchronous invocation.
  timeout = 220

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.deploy_function.id]
  }

  environment {
    variables = {
      CLUSTER_NAME        = aws_eks_cluster.this.name
      CLUSTER_ENDPOINT    = aws_eks_cluster.this.endpoint
      CLUSTER_CERTIFICATE = aws_eks_cluster.this.certificate_authority[0].data
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.deploy_function.name
  }

  # Set by the spend limit and removed by the account setup; the provisioning
  # role may not change it, so a plan during a spend stop must not either.
  lifecycle {
    enabled        = var.runtime_enabled
    ignore_changes = [reserved_concurrent_executions]
  }

  depends_on = [aws_iam_role_policy.deploy_function]
}

resource "aws_eks_access_entry" "deploy_function" {
  cluster_name      = aws_eks_cluster.this.name
  principal_arn     = aws_iam_role.deploy_function.arn
  kubernetes_groups = [local.deployment_group]
  type              = "STANDARD"

  lifecycle {
    enabled = var.runtime_enabled && !var.runtime_access_fenced
  }
}

# The deployment function can be read by its exact name. Keep the lookup in
# the check so an absent function on initial creation or after removal is a
# warning, while an existing stopped function still reports zero concurrency.
check "deploy_function_not_blocked" {
  data "aws_lambda_function" "deploy" {
    function_name = local.deploy_function
  }

  assert {
    condition     = data.aws_lambda_function.deploy.reserved_concurrent_executions != 0
    error_message = "The spend limit has blocked the deployment function; an account administrator lifts it with setup-account.sh --resume."
  }
}
