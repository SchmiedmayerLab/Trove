#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The deployment function's Kubernetes group, from its access entry in ../aws,
# may get and patch the root Application and nothing else. RBAC cannot limit
# which fields a patch writes; the function's code does.

resource "kubernetes_role_v1" "deployment" {
  metadata {
    name      = "trove-deployment"
    namespace = local.root.metadata.namespace
  }

  rule {
    api_groups     = ["argoproj.io"]
    resources      = ["applications"]
    resource_names = [local.root.metadata.name]
    verbs          = ["get", "patch"]
  }

  depends_on = [helm_release.argocd]
}

resource "kubernetes_role_binding_v1" "deployment" {
  metadata {
    name      = "trove-deployment"
    namespace = local.root.metadata.namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.deployment.metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = local.infrastructure.deployment_group
  }
}
