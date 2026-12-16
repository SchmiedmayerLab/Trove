#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # Partial configuration: bucket, key and region come from a local backend.hcl
  # (see backend.hcl.example) passed with -backend-config.
  backend "s3" {}
}

provider "aws" {
  region = var.region

  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  name = "trove-${var.environment}"
  tags = {
    Project     = "Trove"
    Environment = var.environment
  }

  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # The account setup requires this boundary on every role the provisioning role creates.
  permissions_boundary = "arn:${local.partition}:iam::${local.account_id}:policy/${local.name}-boundary"
  # Operators assume the provisioning role to apply this configuration; it receives cluster administration.
  provisioning_role_arn = "arn:${local.partition}:iam::${local.account_id}:role/${local.name}-deployer"
}
