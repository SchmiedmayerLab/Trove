#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  secrets = toset([
    "server-db-credentials",
    "server-runtime-db-credentials",
    # The login of the artifact cleanup CronJob.
    "server-cleanup-db-credentials",
    "keycloak-db-credentials",
    "keycloak-admin-credentials",
    "server-credentials",
    "source-identity-keyring",
    # Read only with an identity provider (infrastructure/components/identity-provider).
    "identity-provider-credentials",
    # Read only with an inference provider (apps/components/inference-provider).
    "inference-keyring",
    # Read only with a directory lookup (infrastructure/components/directory).
    "directory-credentials",
  ])

  # The server writes each platform inference credential, sealed with the
  # inference keyring, to its own secret NAMESPACE-CREDENTIAL. These secrets
  # are not managed here.
  inference_platform_namespace = "${local.name}-inference-platform"

  # Dev retains the zero-day deletion window for approved retirement.
  secret_recovery_window_days = coalesce(var.secret_recovery_window_days, var.environment == "dev" ? 0 : 7)
}

# Secret containers only. tools/write_aws_secrets.py writes the values
# directly to Secrets Manager, so no value enters the OpenTofu state.
resource "aws_secretsmanager_secret" "deployment" {
  for_each = local.secrets

  name                    = each.key
  recovery_window_in_days = local.secret_recovery_window_days

  lifecycle {
    prevent_destroy = true
  }
}

# The inference provider's key, which an operator writes as AWS.md describes
# under Inference Provider. Only the database operator reads it, to import it
# into the platform credential vault; External Secrets cannot read it.
resource "aws_secretsmanager_secret" "inference_provider_key" {
  name                    = "inference-provider-key"
  recovery_window_in_days = local.secret_recovery_window_days

  lifecycle {
    prevent_destroy = true
  }
}

# Metadata only; the store, retained access policy and values belong to the
# environment operator.
data "aws_secretsmanager_secret" "certificate" {
  count = var.environment == "tlsrehearsal" ? 0 : 1
  arn   = var.certificate_secret_arn

  lifecycle {
    precondition {
      condition     = can(regex("^arn:aws:secretsmanager:${var.region}:${local.account_id}:secret:tls-certificate-[A-Za-z0-9]{6}$", var.certificate_secret_arn))
      error_message = "The certificate store must belong to the deployment account and region."
    }

    postcondition {
      condition = (
        self.arn == var.certificate_secret_arn &&
        lookup(self.tags, "Environment", "") == var.environment &&
        lookup(self.tags, "Hostname", "") == local.hostname &&
        lookup(self.tags, "managed-by", "") == "external-secrets"
      )
      error_message = "The certificate store ARN, Environment, Hostname and managed-by metadata must match the deployment."
    }
  }
}
