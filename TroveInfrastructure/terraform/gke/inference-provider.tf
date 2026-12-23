#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The inference provider's route file and allowances, rendered by the module
# that every deployment shares, with the secrets they name. The server keeps
# the platform credentials as versions of trove-inference-platform; the
# database operator imports the provider's key from inference-provider-key.
# The server and the operator authenticate as their Kubernetes service
# accounts through Workload Identity Federation, without a Google service
# account. The overlay applies the settings as TroveServer/README.md
# describes under Inference Provider.

data "google_project" "this" {
  project_id = var.project_id
}

locals {
  workload_pool = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject/ns/trove/sa"
}

resource "google_secret_manager_secret" "inference" {
  for_each = toset(["inference-provider-key", "trove-inference-platform"])

  secret_id = each.key
  project   = var.project_id

  replication {
    auto {}
  }

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "inference" {
  for_each = {
    # The server reads and adds versions of the platform credentials.
    server-access = { secret = "trove-inference-platform", role = "roles/secretmanager.secretAccessor", account = "trove-server" }
    server-add    = { secret = "trove-inference-platform", role = "roles/secretmanager.secretVersionAdder", account = "trove-server" }
    # The database operator reads the provider's key, adds the first platform credential of a route generation and
    # reads the previous generation's.
    operator-read   = { secret = "inference-provider-key", role = "roles/secretmanager.secretAccessor", account = "trove-database-operator" }
    operator-add    = { secret = "trove-inference-platform", role = "roles/secretmanager.secretVersionAdder", account = "trove-database-operator" }
    operator-access = { secret = "trove-inference-platform", role = "roles/secretmanager.secretAccessor", account = "trove-database-operator" }
  }

  project   = var.project_id
  secret_id = google_secret_manager_secret.inference[each.value.secret].secret_id
  role      = each.value.role
  member    = "${local.workload_pool}/${each.value.account}"
}

module "inference_provider" {
  source             = "../modules/inference-provider"
  inference_provider = var.inference_provider
  team_names         = [for team in var.initial_teams : team.name]
  platform_vault = {
    google = { project_number = tonumber(data.google_project.this.number), secret_id = "trove-inference-platform" }
  }
  credential_source = "projects/${data.google_project.this.number}/secrets/inference-provider-key"
}

output "inference_provider_egress" {
  description = "Peers and port of the server's egress to the provider for the NetworkPolicy allow-server-to-inference-provider-egress of the inference-provider component."
  value       = { peers = jsondecode(module.inference_provider.egress_peers), port = module.inference_provider.egress_port }
}

output "inference_provider_settings" {
  description = "Data of the ConfigMap trove-inference-provider for the inference-provider component; empty without an inference provider."
  value       = module.inference_provider.settings
}
