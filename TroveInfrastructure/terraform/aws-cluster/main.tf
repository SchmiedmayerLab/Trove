#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Installs Argo CD, the trove AppProject and the root-aws Application on the
# cluster that ../aws created. Reading that configuration's state keeps the
# Kubernetes and Helm providers from depending on resources of the same apply.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }

  # Partial configuration: bucket, key and region come from a local backend.hcl
  # (see backend.hcl.example) passed with -backend-config.
  backend "s3" {}
}

provider "aws" {
  region = var.region
}

data "terraform_remote_state" "infrastructure" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = var.infrastructure_state_key
    region = var.region
  }

  lifecycle {
    postcondition {
      condition = try(
        try(self.outputs.runtime_enabled, true) == true &&
        length(self.outputs.cluster_name) > 0 && length(self.outputs.cluster_endpoint) > 0,
        false
      )
      error_message = "The AWS runtime must be enabled and have an EKS endpoint before operating on the cluster configuration."
    }
  }
}

locals {
  infrastructure      = data.terraform_remote_state.infrastructure.outputs
  runtime_access_open = try(local.infrastructure.runtime_access_fenced, false) == false
  endpoint            = local.infrastructure.cluster_endpoint

  # In the production API setting the API is reached through the Session
  # Manager port forward, which presents the cluster's own certificate.
  kubernetes = {
    host            = coalesce(var.kubernetes_api_url, local.endpoint)
    tls_server_name = var.kubernetes_api_url == null ? null : trimprefix(local.endpoint, "https://")
    ca_certificate  = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    exec_arguments  = ["eks", "get-token", "--region", var.region, "--cluster-name", local.infrastructure.cluster_name, "--output", "json"]
  }
}

data "aws_eks_cluster" "this" {
  name = local.infrastructure.cluster_name
}

# Short-lived tokens from the AWS CLI; no token enters the state.
provider "kubernetes" {
  host                   = local.kubernetes.host
  tls_server_name        = local.kubernetes.tls_server_name
  cluster_ca_certificate = local.kubernetes.ca_certificate

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = local.kubernetes.exec_arguments
  }
}

provider "helm" {
  kubernetes = {
    host                   = local.kubernetes.host
    tls_server_name        = local.kubernetes.tls_server_name
    cluster_ca_certificate = local.kubernetes.ca_certificate

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = local.kubernetes.exec_arguments
    }
  }
}
