#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Offline checks of the root Application and the project. The providers and the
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
      tls_rehearsal                     = true
      cluster_name                      = "trove-tlsrehearsal"
      cluster_endpoint                  = "https://EXAMPLE.gr7.eu-central-1.eks.amazonaws.com"
      region                            = "eu-central-1"
      hostname                          = "tlsrehearsal.trove.example.net"
      vpc_id                            = "vpc-0a1b2c3d4e5f60718"
      hosted_zone_id                    = "Z0123456789EXAMPLE"
      server_role_arn                   = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-server"
      secret_reader_identity            = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-secret-reader"
      cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-cert-manager"
      load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-load-balancer-controller"
      artifact_bucket                   = "trove-tlsrehearsal-artifacts-20260101"
      backup_bucket                     = "trove-tlsrehearsal-backups-20260101"
      trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-trove-db-backup"
      keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-keycloak-db-backup"
      artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-artifact-backup"
      artifact_cleanup_role_arn         = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-artifact-cleanup"
      backup_alert_role_arn             = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-backup-alert"
      backup_alert_topic_arn            = "arn:aws:sns:eu-central-1:111122223333:trove-tlsrehearsal-spend-reports"
      load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
      deployment_group                  = "trove-deployment"
      load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
      load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
      storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
      sts_endpoint_ips                  = ["10.20.32.21", "10.20.64.21"]
      secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
      source_identity_keyring_secret    = "source-identity-keyring"
      account_id                        = "111122223333"
      database_operator_role_arn        = "arn:aws:iam::111122223333:role/trove-tlsrehearsal-database-operator"
      inference_provider_key_secret     = "inference-provider-key"
      inference_platform_namespace      = "trove-tlsrehearsal-inference-platform"
      archive_generation                = "20000000-0000-4000-8000-000000000002"
      tags                              = { Project = "Trove", Environment = "tlsrehearsal" }
    }
  }
}

variables {
  state_bucket       = "trove-tlsrehearsal-tofu-state-111122223333"
  region             = "eu-central-1"
  initial_revision   = "1111111111111111111111111111111111111111"
  archive_generation = "20000000-0000-4000-8000-000000000002"
}

run "rehearsal_patches_both_root_applications" {
  command = plan

  variables {
    staging_certificate = true
  }

  assert {
    condition = alltrue([
      for child in ["infrastructure", "apps"] : one([
        for patch in kubernetes_manifest.root.manifest.spec.source.kustomize.patches :
        yamldecode(patch.patch).spec.source.kustomize.components
        if patch.target.kind == "Application" && patch.target.name == child
      ]) == ["../components/staging-certificate"]
    ])
    error_message = "The root must select the rehearsal component for both infrastructure and apps."
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.apps_overlay == "aws-dev" &&
      length(data.aws_secretsmanager_secret.certificate) == 0 &&
      length(data.kubernetes_resource.certificate_candidate) == 0
    )
    error_message = "The isolated rehearsal uses its own consumers and issuer without trusted registration or candidate activation reads."
  }
}

run "rehearsal_refuses_the_trusted_issuer" {
  command = plan

  expect_failures = [terraform_data.site_values]
}

run "rehearsal_refuses_publisher_activation" {
  command = plan
  variables {
    staging_certificate    = true
    certificate_generation = "generation-1"
  }
  expect_failures = [var.certificate_generation]
}
