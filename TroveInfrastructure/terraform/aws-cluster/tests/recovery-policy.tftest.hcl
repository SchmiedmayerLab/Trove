#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Offline checks of disposable recovery site values. The providers and the
# ../aws state are mocked; nothing is created.

mock_provider "aws" {
  mock_data "aws_eks_cluster" {
    defaults = { certificate_authority = [{ data = "Q0E=" }] }
  }
}

mock_provider "helm" {}

mock_provider "kubernetes" {}

override_data {
  target = data.terraform_remote_state.infrastructure
  values = {
    outputs = {
      runtime_enabled                   = true
      runtime_access_fenced             = false
      cluster_name                      = "trove-dev"
      cluster_endpoint                  = "https://EXAMPLE.gr7.eu-central-1.eks.amazonaws.com"
      region                            = "eu-central-1"
      hostname                          = "dev.trove.example.net"
      vpc_id                            = "vpc-0a1b2c3d4e5f60718"
      hosted_zone_id                    = "Z0123456789EXAMPLE"
      server_role_arn                   = "arn:aws:iam::111122223333:role/trove-dev-server"
      secret_reader_identity            = "arn:aws:iam::111122223333:role/trove-dev-secret-reader"
      cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-dev-cert-manager"
      load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-dev-load-balancer-controller"
      artifact_bucket                   = "trove-dev-artifacts-20260101"
      backup_bucket                     = "trove-dev-backups-20260101"
      trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-dev-trove-db-backup"
      keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-dev-keycloak-db-backup"
      artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-dev-artifact-backup"
      artifact_cleanup_role_arn         = "arn:aws:iam::111122223333:role/trove-dev-artifact-cleanup"
      backup_alert_role_arn             = "arn:aws:iam::111122223333:role/trove-dev-backup-alert"
      backup_alert_topic_arn            = "arn:aws:sns:eu-central-1:111122223333:trove-dev-spend-reports"
      load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
      deployment_group                  = "trove-deployment"
      load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
      load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
      storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
      secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
      source_identity_keyring_secret    = "source-identity-keyring"
      account_id                        = "111122223333"
      database_operator_role_arn        = "arn:aws:iam::111122223333:role/trove-dev-database-operator"
      inference_provider_key_secret     = "inference-provider-key"
      inference_platform_namespace      = "trove-dev-inference-platform"
      tags                              = { Project = "Trove", Environment = "dev" }
      recovery_policy                   = { mode = "disposable", window_days = null }
    }
  }
}

variables {
  state_bucket     = "trove-dev-tofu-state-111122223333"
  region           = "eu-central-1"
  initial_revision = "1111111111111111111111111111111111111111"
}

run "disposable_development_uses_the_disposable_infrastructure_overlay" {
  command = plan

  assert {
    condition = (
      terraform_data.site_values.input.infrastructure_overlay == "aws-dev-disposable" &&
      strcontains(local.site_patches[0].patch, "TroveInfrastructure/infrastructure/aws-dev-disposable") &&
      !strcontains(local.site_patches[0].patch, "trove-backup") &&
      !strcontains(local.site_patches[0].patch, "trove-artifact-backup") &&
      !strcontains(local.site_patches[0].patch, "serviceAccountTemplate") &&
      strcontains(local.site_patches[1].patch, "TroveInfrastructure/apps/closed")
    )
    error_message = "Disposable recovery omits the backup patches and keeps consumers closed until certificate activation."
  }
}

run "disposable_recovery_is_independent_of_sizing" {
  command = plan

  variables {
    overlay = "aws"
  }

  assert {
    condition = (
      terraform_data.site_values.input.infrastructure_overlay == "aws-disposable" &&
      strcontains(local.site_patches[0].patch, "TroveInfrastructure/infrastructure/aws-disposable") &&
      strcontains(local.site_patches[1].patch, "TroveInfrastructure/apps/closed")
    )
    error_message = "Environment identity determines which lifecycle modes are allowed, regardless of sizing."
  }
}

run "disposable_recovery_rejects_an_inconsistent_environment" {
  command = plan

  variables {
    state_bucket = "trove-staging-tofu-state-111122223333"
  }

  expect_failures = [terraform_data.site_values]
}
