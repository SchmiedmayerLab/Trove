#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

output "configured" {
  description = "Whether the deployment has a directory lookup."
  value       = local.configured
}

output "server_settings" {
  description = "Settings of trove-server-config for the directory lookup; empty without a directory."
  value       = local.server_settings
}

output "port" {
  description = "TCP port of the directory that the server's egress policy allows."
  value       = local.port
}
