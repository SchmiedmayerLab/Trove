#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The researcher realm's identity provider settings, rendered and validated by
# the module that every deployment shares.

module "identity_provider" {
  source            = "../modules/identity-provider"
  identity_provider = var.identity_provider
  initial_teams     = var.initial_teams
}

locals {
  configured                 = module.identity_provider.configured
  identity_provider_settings = module.identity_provider.settings
  server_identity_claim      = module.identity_provider.server_identity_claim
  server_initial_teams       = module.identity_provider.server_initial_teams
}

# The server's directory lookup, rendered and validated by the module that every deployment shares.
module "directory" {
  source    = "../modules/directory"
  directory = var.directory
}
