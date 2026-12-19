#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

output "configured" {
  description = "Whether the deployment has an inference provider."
  value       = local.configured
}

output "routes" {
  description = "The route file of INFERENCE_CONFIGURATION_FILE, as JSON; empty without a provider."
  value       = local.routes
}

output "settings" {
  description = "Data of the ConfigMap trove-inference-provider; empty without a provider."
  value = local.configured ? {
    "routes.json"               = local.routes
    INFERENCE_ALLOWANCE_LIMITS  = local.allowances
    INFERENCE_CREDENTIAL_SOURCE = var.credential_source
  } : {}
}

output "team_ids" {
  description = "Identifiers of the initial teams, as the server creates them."
  value       = local.team_ids
}

output "egress_peers" {
  description = "Peers of the server's NetworkPolicy egress to the provider, as JSON."
  value       = jsonencode(local.egress_peers)
}

output "egress_port" {
  description = "Port of the provider's endpoint."
  value       = local.egress_port
}
