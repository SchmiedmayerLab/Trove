#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  # The suspended publisher is staged by the closed root before activation.
  # An independently selected candidate must match both Applications and the
  # publisher that Argo CD has rendered into the cluster.
  certificate_candidate_required = local.certificate_active && var.certificate_candidate != null
  certificate_candidate_sources = {
    root            = { api_version = "argoproj.io/v1alpha1", kind = "Application", namespace = "argocd", name = "root-aws" }
    infrastructure  = { api_version = "argoproj.io/v1alpha1", kind = "Application", namespace = "argocd", name = "infrastructure" }
    publisher       = { api_version = "batch/v1", kind = "CronJob", namespace = "trove", name = "trove-certificate-publisher" }
    service_account = { api_version = "v1", kind = "ServiceAccount", namespace = "trove", name = "trove-certificate-publisher" }
  }

  certificate_candidate_annotations = var.certificate_candidate == null ? {} : {
    "troveplatform.org/revision"                  = var.certificate_candidate.revision
    "troveplatform.org/server-digest"             = var.certificate_candidate.server_digest
    "troveplatform.org/web-digest"                = var.certificate_candidate.web_digest
    "troveplatform.org/fhir-validator-digest"     = var.certificate_candidate.fhir_validator_digest
    "troveplatform.org/document-extractor-digest" = var.certificate_candidate.document_extractor_digest
    "troveplatform.org/fhir-validator-identity"   = var.certificate_candidate.fhir_validator_identity
  }
  certificate_candidate_image = var.certificate_candidate == null ? "" : "ghcr.io/schmiedmayerlab/trove-server@${var.certificate_candidate.server_digest}"

  certificate_root            = try(data.kubernetes_resource.certificate_candidate["root"].object, null)
  certificate_infrastructure  = try(data.kubernetes_resource.certificate_candidate["infrastructure"].object, null)
  certificate_publisher       = try(data.kubernetes_resource.certificate_candidate["publisher"].object, null)
  certificate_service_account = try(data.kubernetes_resource.certificate_candidate["service_account"].object, null)

  # tools/recover_aws_environment.py holds a restore this way: the root with automated.enabled = false and its children
  # without automated sync. The restored databases then differ from the root until sync is released, so this hold accepts
  # Applications that are out of sync when their last completed sync deployed the candidate.
  certificate_restore_held = (
    var.recovery_bootstrap != null &&
    try(local.certificate_root.spec.syncPolicy.automated.enabled == false, false) &&
    try(local.certificate_infrastructure.spec.syncPolicy.automated, null) == null
  )
  certificate_candidate_synchronized = local.certificate_candidate_required ? alltrue([
    for application in [local.certificate_root, local.certificate_infrastructure] :
    try(application.status.sync.revision == var.certificate_candidate.revision, false) && (
      try(application.status.sync.status == "Synced", false) ||
      local.certificate_restore_held && try(
        application.status.sync.status == "OutOfSync" &&
        reverse(application.status.history)[0].revision == var.certificate_candidate.revision,
        false
      )
    )
  ]) : false
  certificate_candidate_matches = local.certificate_candidate_required ? local.certificate_candidate_synchronized && try(
    local.certificate_root.spec.source.repoURL == local.root.spec.source.repoURL &&
    local.certificate_root.spec.source.path == local.root.spec.source.path &&
    local.certificate_root.spec.source.targetRevision == var.certificate_candidate.revision &&
    alltrue([for key, value in local.certificate_candidate_annotations :
      local.certificate_root.spec.source.kustomize.commonAnnotations[key] == value
    ]) &&
    local.certificate_infrastructure.spec.source.repoURL == local.root.spec.source.repoURL &&
    local.certificate_infrastructure.spec.source.path == "TroveInfrastructure/infrastructure/${local.infrastructure_overlay}" &&
    local.certificate_infrastructure.spec.source.targetRevision == var.certificate_candidate.revision &&
    tolist(local.certificate_infrastructure.spec.source.kustomize.images) == tolist([local.certificate_candidate_image]) &&
    local.certificate_service_account.apiVersion == "v1" &&
    local.certificate_service_account.kind == "ServiceAccount" &&
    local.certificate_service_account.metadata.namespace == "trove" &&
    local.certificate_service_account.metadata.name == "trove-certificate-publisher" &&
    try(local.certificate_service_account.metadata.deletionTimestamp, null) == null &&
    local.certificate_service_account.metadata.annotations["eks.amazonaws.com/role-arn"] == local.certificate_role_arn &&
    local.certificate_publisher.spec.jobTemplate.spec.template.spec.serviceAccountName == "trove-certificate-publisher" &&
    length(local.certificate_publisher.spec.jobTemplate.spec.template.spec.containers) == 1 &&
    local.certificate_publisher.spec.jobTemplate.spec.template.spec.containers[0].image == local.certificate_candidate_image &&
    tolist(local.certificate_publisher.spec.jobTemplate.spec.template.spec.containers[0].command) == tolist(["./TroveServer", "publish-certificate"]),
    false
  ) : false
}

# Keep one marker for the entire cluster lifecycle with the reviewed inputs.
resource "terraform_data" "certificate_activation" {
  count = 1

  input = {
    candidate  = var.certificate_candidate
    generation = var.certificate_generation
    ready      = var.certificate_serving_ready
  }

  lifecycle {
    # Preserve the original indexed state and ignore its obsolete replacement trigger.
    ignore_changes = [triggers_replace]
  }
}

# Refresh the evidence on every active apply, including retries of the same
# candidate, without making the reviewed marker inputs unknown during planning.
resource "terraform_data" "certificate_activation_refresh" {
  input = local.certificate_candidate_required ? timestamp() : null
}

# Inspect actual existing objects, never the prospective Terraform manifest.
# An initial closed apply needs no candidate and performs none of these reads.
data "kubernetes_resource" "certificate_candidate" {
  for_each = local.certificate_candidate_required ? local.certificate_candidate_sources : {}

  api_version = each.value.api_version
  kind        = each.value.kind

  metadata {
    name      = each.value.name
    namespace = each.value.namespace
  }

  depends_on = [terraform_data.certificate_activation, terraform_data.certificate_activation_refresh]
}
