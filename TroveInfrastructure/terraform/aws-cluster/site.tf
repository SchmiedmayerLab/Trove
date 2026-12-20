#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Site values from the ../aws outputs, rendered into the root's Kustomize
# patches. Nothing account-specific is committed.

locals {
  # Infrastructure owns the policy. State created before this output existed
  # keeps the existing bounded recovery configuration until the output is available.
  recovery_policy = try(local.infrastructure.recovery_policy, { mode = "bounded", window_days = 14 })
  recovery_mode   = try(coalesce(local.recovery_policy.mode, "invalid"), "invalid")

  peers = {
    for name, addresses in {
      # The Kubernetes Service address and the private EKS API addresses.
      api              = concat([local.infrastructure.kubernetes_service_ip], local.infrastructure.kubernetes_api_private_ips)
      load_balancer    = local.infrastructure.load_balancer_addresses
      storage_endpoint = local.infrastructure.storage_endpoint_ips
      secrets_manager  = local.infrastructure.secrets_manager_endpoint_ips
    } : name => jsonencode([for address in addresses : { ipBlock = { cidr = "${address}/32" } }])
  }

  site_values = {
    overlay                           = var.overlay
    infrastructure_overlay            = local.recovery_mode == "disposable" ? "${var.overlay}-disposable" : var.overlay
    recovery_mode                     = local.recovery_mode
    recovery_window                   = try("${local.recovery_policy.window_days}d", "disabled")
    hostname                          = local.infrastructure.hostname
    region                            = local.infrastructure.region
    cluster_name                      = local.infrastructure.cluster_name
    vpc_id                            = local.infrastructure.vpc_id
    hosted_zone_id                    = local.infrastructure.hosted_zone_id
    server_role_arn                   = local.infrastructure.server_role_arn
    secret_reader_role_arn            = local.infrastructure.secret_reader_identity
    cert_manager_role_arn             = local.infrastructure.cert_manager_role_arn
    load_balancer_controller_role_arn = local.infrastructure.load_balancer_controller_role_arn
    artifact_bucket                   = local.infrastructure.artifact_bucket
    backup_bucket                     = local.infrastructure.backup_bucket
    trove_db_backup_role_arn          = local.infrastructure.trove_db_backup_role_arn
    keycloak_db_backup_role_arn       = local.infrastructure.keycloak_db_backup_role_arn
    artifact_backup_role_arn          = local.infrastructure.artifact_backup_role_arn
    artifact_cleanup_role_arn         = local.infrastructure.artifact_cleanup_role_arn
    load_balancer_subnets             = join(",", local.infrastructure.load_balancer_subnet_ids)
    load_balancer_allocations         = join(",", local.infrastructure.load_balancer_allocation_ids)
    default_tags                      = jsonencode(local.infrastructure.tags)
    api_peers                         = local.peers.api
    load_balancer_peers               = local.peers.load_balancer
    storage_endpoint_peers            = local.peers.storage_endpoint
    secrets_manager_peers             = local.peers.secrets_manager
    keyring_secret                    = local.infrastructure.source_identity_keyring_secret
    infrastructure_components = jsonencode(concat(
      local.configured ? ["../components/identity-provider"] : [],
      module.directory.configured ? ["../components/directory"] : [],
      var.staging_certificate ? ["../components/staging-certificate"] : [],
    ))
    identity_provider_settings = jsonencode(local.identity_provider_settings)
    # Settings of the server's team invitations; an empty value counts as unset.
    identity_claim          = jsonencode(local.configured ? local.server_identity_claim : "")
    team_invitation_domains = jsonencode(join(",", var.team_invitation_domains))
    initial_teams           = jsonencode(local.server_initial_teams)
    # Rolls the server pods when the list changes, without identities in the pod metadata.
    initial_teams_digest = sha256(local.server_initial_teams)
    # The inference provider component and its settings, when the site has a provider.
    apps_components             = jsonencode(module.inference_provider.configured ? ["../components/inference-provider"] : [])
    inference_provider_settings = jsonencode(module.inference_provider.settings)
    database_operator_role_arn  = local.infrastructure.database_operator_role_arn
    # The provider's address ranges, or every public address, and the port of its endpoint.
    inference_provider_peers = module.inference_provider.egress_peers
    inference_provider_port  = tostring(module.inference_provider.egress_port)
    # Rolls the server pods when the route file changes; the server reads it at start.
    inference_routes_digest = sha256(module.inference_provider.routes)
    # The directory lookup's settings of trove-server-config, empty without a directory, and the port its egress
    # policy allows.
    directory_settings        = jsonencode(module.directory.server_settings)
    directory_settings_digest = sha256(jsonencode(module.directory.server_settings))
    directory_port            = module.directory.port
  }

  # Built here with jsonencode from validated variables; JSON on one line is valid YAML.
  encoded_site_values = [
    "infrastructure_components", "identity_provider_settings", "identity_claim", "team_invitation_domains", "initial_teams",
    "apps_components", "inference_provider_settings", "directory_settings",
  ]

  # Known at plan time, so a plan shows the changed patches. A value with
  # characters that break the YAML yields null here; the root depends on the
  # precondition below, which reports it first.
  site_patches = try(yamldecode(templatefile("${path.module}/site-patches.yaml.tftpl", local.site_values)), null)
}

# The values are inserted into YAML without quoting, so each one must stay
# within the characters its kind of value uses.
resource "terraform_data" "site_values" {
  input = local.site_values

  lifecycle {
    precondition {
      condition     = local.runtime_access_open
      error_message = "Normal site rendering requires the AWS runtime access fence to be open. A fenced runtime requires a separate recovery bootstrap."
    }

    precondition {
      condition = try(
        local.recovery_mode == "bounded" ? (
          local.recovery_policy.window_days > 0 && floor(local.recovery_policy.window_days) == local.recovery_policy.window_days
          ) : (
          local.recovery_mode == "disposable" && local.recovery_policy.window_days == null &&
          local.infrastructure.tags.Environment == "dev" && local.infrastructure.cluster_name == "trove-dev" &&
          var.state_bucket == "trove-dev-tofu-state-${local.infrastructure.account_id}"
        ), false
      )
      error_message = "The infrastructure state must specify bounded recovery with positive whole days, or disposable recovery for the dev account and cluster only."
    }

    precondition {
      condition = alltrue([
        for name, value in local.site_values :
        contains(local.encoded_site_values, name) || can(regex(endswith(name, "_peers") || name == "default_tags" ? "^[][{}\":,./A-Za-z0-9_ -]+$" : "^[A-Za-z0-9:/.,_-]+$", value))
      ])
      error_message = "A site value contains characters outside its expected set."
    }

    precondition {
      condition = (
        length(local.infrastructure.kubernetes_api_private_ips) > 0 &&
        length(local.infrastructure.storage_endpoint_ips) > 0 &&
        length(local.infrastructure.secrets_manager_endpoint_ips) > 0 &&
        length(local.infrastructure.load_balancer_addresses) == length(local.infrastructure.load_balancer_subnet_ids)
      )
      error_message = "The ../aws outputs lack the API or endpoint addresses; review and apply a saved refresh-only plan there first."
    }
  }
}
