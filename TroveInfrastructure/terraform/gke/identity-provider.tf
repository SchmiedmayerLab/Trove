#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The researcher realm's identity provider settings, rendered and validated by
# the module that every deployment shares. The overlay applies them as
# TroveInfrastructure/README.md describes under Identity Provider.

module "identity_provider" {
  source            = "../modules/identity-provider"
  identity_provider = var.identity_provider
  initial_teams     = var.initial_teams
}

output "identity_provider_settings" {
  description = "Data of the ConfigMap keycloak-identity-provider for the identity-provider component; empty without an identity provider."
  value       = module.identity_provider.settings
}

output "identity_provider_server_settings" {
  description = "Settings of trove-server-config that go with the identity provider."
  value       = module.identity_provider.configured ? { KEYCLOAK_IDENTITY_CLAIM = module.identity_provider.server_identity_claim } : {}
}

output "initial_teams_server_settings" {
  description = "Settings of trove-server-config with the initial teams; empty without initial teams."
  value       = module.identity_provider.server_initial_teams == "" ? {} : { INITIAL_TEAMS = module.identity_provider.server_initial_teams }
}

# The server's directory lookup, rendered and validated by the module that every deployment shares. The overlay adds
# infrastructure/components/directory and these settings when the deployment has a directory.
module "directory" {
  source    = "../modules/directory"
  directory = var.directory
}

output "directory_server_settings" {
  description = "Settings of trove-server-config for the directory lookup; empty without a directory."
  value       = module.directory.server_settings
}

output "directory_port" {
  description = "Port of the directory that allow-server-to-directory-egress allows; the component allows 636."
  value       = module.directory.port
}
