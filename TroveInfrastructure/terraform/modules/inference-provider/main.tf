#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The route file and allowances of the deployment's inference provider, which
# the server and the database operator read. Every deployment renders them
# here, so AWS and GKE describe the provider the same way.

terraform {
  required_version = ">= 1.10"
}

locals {
  configured = var.inference_provider != null

  # The server names each initial team with the name-based UUID of its name in
  # this namespace (InitialTeams.namespace).
  team_ids = [for name in var.team_names : uuidv5("1b671a64-40d5-491e-99b0-da01ff1f3341", name)]

  allowance = "deployment-provider"

  # One member set for the configured store; the other sets stay empty.
  aws_vault = {
    for name, value in {
      platformAWSSecret = {
        partition       = "aws"
        region          = try(var.platform_vault.aws.region, "")
        accountID       = try(var.platform_vault.aws.account_id, "")
        secretNamespace = try(var.platform_vault.aws.namespace, "")
      }
    } : name => value if var.platform_vault.aws != null
  }
  google_project = {
    for name, value in { platformSecretProjectNumber = try(var.platform_vault.google.project_number, 0) } :
    name => value if var.platform_vault.google != null
  }
  google_secret = {
    for name, value in { platformSecretID = try(var.platform_vault.google.secret_id, "") } :
    name => value if var.platform_vault.google != null
  }

  route = local.configured ? merge({
    id                  = "provider"
    generation          = var.inference_provider.generation
    revision            = "generation-${var.inference_provider.generation}"
    endpoint            = var.inference_provider.base_url
    model               = var.inference_provider.model
    upstreamAllowanceID = local.allowance
    dataHandlingPolicy  = var.inference_provider.data_handling_policy
    storeResponses      = false
    platformTeamIDs     = local.team_ids
    # Bounds of one hosted authoring request.
    inputBytes     = 262144
    outputBytes    = 131072
    inputTokens    = 131072
    outputTokens   = 32768
    wireBytes      = 524288
    timeoutSeconds = 120
  }, local.aws_vault, local.google_project, local.google_secret) : null

  routes = local.configured ? jsonencode({ version = 1, routes = [local.route] }) : ""

  # The server's egress to the provider: its address ranges, or every public address, on the base URL's port.
  # NetworkPolicy selects addresses, not host names.
  public = [{ ipBlock = { cidr = "0.0.0.0/0", except = [
    "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
  ] } }]
  egress_peers = try([for range in var.inference_provider.egress_cidrs : { ipBlock = { cidr = range } }], local.public)
  egress_port  = local.configured ? tonumber(coalesce(regex("^https://[^/:]+(?::([0-9]+))?", var.inference_provider.base_url)[0], "443")) : 443
  allowances = local.configured ? jsonencode([{
    id          = local.allowance
    dailyInput  = var.inference_provider.daily_input_tokens
    dailyOutput = var.inference_provider.daily_output_tokens
  }]) : ""
}

resource "terraform_data" "teams" {
  count = local.configured ? 1 : 0

  lifecycle {
    precondition {
      condition     = length(var.team_names) > 0
      error_message = "The inference provider serves the initial teams; list at least one in initial_teams."
    }

    precondition {
      condition     = var.credential_source != ""
      error_message = "The inference provider needs the secret that holds its key."
    }
  }
}
