#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  repository = "../.."
  # The chart version that tools/setup.py installs, with the same values files.
  argocd_chart_version = regex("ARGOCD_CHART_VERSION = \"([0-9.]+)\"", file("${local.repository}/tools/setup.py"))[0]

  project = yamldecode(file("${local.repository}/argocd-apps/aws/project.yaml"))
  root    = yamldecode(file("${local.repository}/argocd-apps/aws/root-app.yaml"))
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = local.argocd_chart_version
  values = [
    file("${local.repository}/bootstrap/helm-values/base.yaml"),
    file("${local.repository}/bootstrap/helm-values/aws.yaml"),
  ]
  wait    = true
  timeout = 600

  lifecycle {
    precondition {
      condition     = local.runtime_access_open
      error_message = "Normal Argo CD installation requires the AWS runtime access fence to be open. A fenced runtime requires a separate recovery bootstrap."
    }
  }
}

resource "kubernetes_manifest" "project" {
  manifest = local.project

  depends_on = [helm_release.argocd]
}

# Created once with this commit; ignore_changes keeps a later value of the
# variable from reaching the root.
resource "terraform_data" "initial_revision" {
  input = var.initial_revision

  lifecycle {
    ignore_changes = [input]
  }
}

# OpenTofu owns the root's site values in spec.source.kustomize.patches. A
# deployment owns spec.source.targetRevision and the troveplatform.org
# annotations in spec.source.kustomize.commonAnnotations: as computed fields,
# a plan takes them from the cluster, so it shows no change after a
# deployment and an apply sends them back unchanged.
resource "kubernetes_manifest" "root" {
  manifest = merge(local.root, {
    spec = merge(local.root.spec, {
      source = merge(local.root.spec.source, {
        targetRevision = terraform_data.initial_revision.output
        # The overlay commits placeholder annotations; Argo CD replaces them
        # only with forceCommonAnnotations (kustomize edit add annotation --force).
        kustomize = { patches = local.site_patches, forceCommonAnnotations = true }
      })
    })
  })

  computed_fields = [
    "metadata.annotations",
    "metadata.labels",
    "spec.source.targetRevision",
    "spec.source.kustomize.commonAnnotations",
  ]

  field_manager {
    name = "opentofu"
  }

  lifecycle {
    precondition {
      condition     = local.runtime_access_open
      error_message = "Normal root Application installation requires the AWS runtime access fence to be open."
    }

    precondition {
      condition     = local.site_patches != null
      error_message = "The site values do not render into valid Kustomize patches."
    }
  }

  depends_on = [kubernetes_manifest.project, terraform_data.site_values]
}
