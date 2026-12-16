#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

variable "region" {
  description = "AWS region of the cluster and the state bucket."
  type        = string
  default     = "us-west-2"
}

variable "state_bucket" {
  description = "State bucket of the account setup, trove-<environment>-tofu-state-<account id>."
  type        = string
}

variable "infrastructure_state_key" {
  description = "State key of the ../aws configuration in the state bucket."
  type        = string
  default     = "aws/terraform.tfstate"
}

variable "overlay" {
  description = "AWS overlay for the infrastructure and apps Applications: aws-dev (development sizing) or aws."
  type        = string
  default     = "aws-dev"

  validation {
    condition     = contains(["aws", "aws-dev"], var.overlay)
    error_message = "The overlay is aws or aws-dev."
  }
}

variable "initial_revision" {
  description = "Commit that root-aws starts from. Used only when the root is created; a deployment sets the revision afterwards."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.initial_revision))
    error_message = "The initial revision is a full 40-character lowercase commit hash."
  }
}

variable "kubernetes_api_url" {
  description = "API address to use instead of the cluster endpoint, such as https://127.0.0.1:8443 for the port forward of the production API setting."
  type        = string
  default     = null

  validation {
    condition     = var.kubernetes_api_url == null || can(regex("^https://", var.kubernetes_api_url))
    error_message = "The API address starts with https://."
  }
}
