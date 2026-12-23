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
    # The client secret of the identity provider, read only with the identity-provider component.
    "identity-provider-credentials",
    # The keys that seal platform inference credentials, read only with the inference-provider component.
    "inference-keyring",
    # Read only with a directory lookup (infrastructure/components/directory).
    "directory-credentials",
  ])
}

resource "google_secret_manager_secret" "secrets" {
  for_each = local.secrets

  secret_id = each.key
  project   = var.project_id

  replication {
    auto {}
  }

  depends_on = [google_project_service.apis]
}

# Operators provision values through Secret Manager before synchronization.
# Missing values must block deployment; never seed production with known passwords.
