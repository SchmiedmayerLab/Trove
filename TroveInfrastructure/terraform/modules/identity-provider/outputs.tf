#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

output "configured" {
  description = "Whether researchers sign in through the identity provider."
  value       = local.configured
}

output "settings" {
  description = "Environment of the realm import: the data of the ConfigMap keycloak-identity-provider. Empty without an identity provider."
  value       = local.identity_provider_settings
}

output "platform_admin_role" {
  description = "Realm role that the administrators mapper grants, which the server receives as KEYCLOAK_PLATFORM_ADMIN_ROLE."
  value       = local.platform_admin_role
}

output "server_identity_claim" {
  description = "Claim of researcher tokens that the server receives as KEYCLOAK_IDENTITY_CLAIM; empty without an identity provider."
  value       = local.configured ? local.server_identity_claim : ""
}

output "server_initial_teams" {
  description = "Initial teams that the server receives as INITIAL_TEAMS, as JSON; empty when none are listed."
  value       = length(var.initial_teams) == 0 ? "" : jsonencode(var.initial_teams)
}
