#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The route file and allowances of the inference provider, rendered by the
# module that every deployment shares. The platform credentials are secrets
# of the deployment's account that the server writes under the name prefix
# from ../aws; the database operator imports the provider's key from the
# secret inference-provider-key.

module "inference_provider" {
  source             = "../modules/inference-provider"
  inference_provider = var.inference_provider
  team_names         = [for team in var.initial_teams : team.name]
  platform_vault = {
    aws = {
      region     = local.infrastructure.region
      account_id = local.infrastructure.account_id
      namespace  = local.infrastructure.inference_platform_namespace
    }
  }
  credential_source = "aws-secrets-manager/${local.infrastructure.region}/${local.infrastructure.inference_provider_key_secret}"
}
