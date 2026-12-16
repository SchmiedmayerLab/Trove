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
    "keycloak-db-credentials",
    "keycloak-admin-credentials",
    "server-credentials",
    "source-identity-keyring",
    # Read only with an identity provider (infrastructure/components/identity-provider).
    "identity-provider-credentials",
  ])
}

# Secret containers only. tools/write_aws_secrets.py writes the values
# directly to Secrets Manager, so no value enters the OpenTofu state.
resource "aws_secretsmanager_secret" "deployment" {
  for_each = local.secrets

  name                    = each.key
  recovery_window_in_days = coalesce(var.secret_recovery_window_days, var.environment == "dev" ? 0 : 7)
}
