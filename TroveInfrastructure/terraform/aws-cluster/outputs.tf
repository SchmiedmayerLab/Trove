#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

output "argocd_chart_version" {
  description = "Installed Argo CD chart version."
  value       = helm_release.argocd.version
}

output "root_application" {
  description = "Namespace and name of the root Application that a deployment patches."
  value       = "${kubernetes_manifest.root.manifest.metadata.namespace}/${kubernetes_manifest.root.manifest.metadata.name}"
}
