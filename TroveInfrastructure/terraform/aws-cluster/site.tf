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
  recovery_policy        = try(local.infrastructure.recovery_policy, { mode = "bounded", window_days = 14 })
  recovery_mode          = try(coalesce(local.recovery_policy.mode, "invalid"), "invalid")
  infrastructure_overlay = local.recovery_mode == "disposable" ? "${var.overlay}-disposable" : var.overlay

  certificate_active      = !var.staging_certificate && var.certificate_generation != null
  certificate_oidc_issuer = local.certificate_active ? try(trimprefix(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://"), "") : ""
  certificate_role_name   = local.certificate_active ? "${local.infrastructure.cluster_name}-certpub-${substr(sha256("${var.certificate_generation}:${local.certificate_oidc_issuer}"), 0, 32)}" : ""
  certificate_role_arn    = local.certificate_active ? "arn:aws:iam::${local.infrastructure.account_id}:role/${local.certificate_role_name}" : ""
  certificate_fence = local.certificate_active ? jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "FenceCertificateStore"
      Effect    = "Deny"
      Principal = "*"
      Action    = "secretsmanager:*"
      Resource  = local.infrastructure.certificate_secret_arn
      Condition = {
        ArnNotEquals  = { "aws:PrincipalArn" = "arn:aws:iam::${local.infrastructure.account_id}:role/${local.infrastructure.cluster_name}-deployer" }
        StringNotLike = { "aws:userid" = "${try(coalesce(local.infrastructure.certificate_publisher_role_id, "invalid"), "invalid")}:*" }
      }
    }]
  }) : ""
  consumers_ready = var.staging_certificate || (local.certificate_active && var.certificate_serving_ready && try(
    data.aws_secretsmanager_secret.certificate[0].tags.ServingBootstrap == "ready", false
  ))

  # The TLS rehearsal has no databases to verify before its consumers become public.
  public_access = local.consumers_ready && (var.staging_certificate || var.public_access)
  internal      = local.consumers_ready && !local.public_access

  peers = {
    for name, addresses in {
      # The Kubernetes Service address and the private EKS API addresses.
      api              = concat([local.infrastructure.kubernetes_service_ip], local.infrastructure.kubernetes_api_private_ips)
      load_balancer    = local.infrastructure.load_balancer_addresses
      storage_endpoint = local.infrastructure.storage_endpoint_ips
      secrets_manager  = local.infrastructure.secrets_manager_endpoint_ips
      sts              = try(local.infrastructure.sts_endpoint_ips, [])
    } : name => jsonencode([for address in addresses : { ipBlock = { cidr = "${address}/32" } }])
  }

  site_values = {
    infrastructure_overlay            = local.infrastructure_overlay
    recovery_mode                     = local.recovery_mode
    archive_generation                = var.archive_generation == null ? "" : var.archive_generation
    trove_db_recovery_source          = lookup(local.recovery_sources, "trove-db", "")
    keycloak_db_recovery_source       = lookup(local.recovery_sources, "keycloak-db", "")
    apps_overlay                      = local.consumers_ready ? var.overlay : "closed"
    public_access                     = tostring(local.public_access)
    certificate_publisher_suspended   = tostring(!local.consumers_ready || !local.certificate_active)
    hostname                          = local.infrastructure.hostname
    region                            = local.infrastructure.region
    cluster_name                      = local.infrastructure.cluster_name
    vpc_id                            = local.infrastructure.vpc_id
    hosted_zone_id                    = local.infrastructure.hosted_zone_id
    server_role_arn                   = local.infrastructure.server_role_arn
    secret_reader_role_arn            = local.infrastructure.secret_reader_identity
    cert_manager_role_arn             = local.infrastructure.cert_manager_role_arn
    certificate_environment           = local.infrastructure.tags.Environment
    certificate_secret_arn            = coalesce(try(local.infrastructure.certificate_secret_arn, null), "disabled")
    certificate_publisher_role_arn    = coalesce(try(local.infrastructure.certificate_publisher_role_arn, null), "disabled")
    certificate_generation            = coalesce(var.certificate_generation, "disabled")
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
    sts_peers                         = local.peers.sts
    keyring_secret                    = local.infrastructure.source_identity_keyring_secret
    infrastructure_components = jsonencode(concat(
      local.configured ? ["../components/identity-provider"] : [],
      module.directory.configured ? ["../components/directory"] : [],
      var.staging_certificate ? ["../components/staging-certificate"] : [],
      !var.staging_certificate ? ["../components/certificate-publication"] : [],
      local.certificate_active ? ["../components/certificate-issuance"] : [],
      !local.consumers_ready ? ["../components/consumers-closed"] : [],
      local.internal ? ["../components/consumers-internal"] : [],
      [for cluster in ["trove-db", "keycloak-db"] : "../components/${cluster}-recovery" if contains(keys(local.recovery_sources), cluster)],
    ))
    identity_provider_settings = jsonencode(local.identity_provider_settings)
    # Settings of the server's team invitations; an empty value counts as unset.
    identity_claim          = jsonencode(local.configured ? local.server_identity_claim : "")
    team_invitation_domains = jsonencode(join(",", var.team_invitation_domains))
    initial_teams           = jsonencode(local.server_initial_teams)
    # Rolls the server pods when the list changes, without identities in the pod metadata.
    initial_teams_digest = sha256(local.server_initial_teams)
    # The inference provider component and its settings, when the site has a provider.
    apps_components = jsonencode(local.consumers_ready ? concat(
      module.inference_provider.configured ? ["../components/inference-provider"] : [],
      var.staging_certificate ? ["../components/staging-certificate"] : [],
      local.internal ? ["../components/consumers-internal"] : [],
    ) : [])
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

  # The archive each restored database was created from.
  recovery_sources = {
    for cluster in try(var.recovery_bootstrap.clusters, []) :
    cluster => join("-", compact([cluster, var.recovery_bootstrap.source_archive_generation]))
  }

  # These values are empty when the site has none.
  optional_site_values = ["archive_generation", "trove_db_recovery_source", "keycloak_db_recovery_source"]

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

# The operator registers these fields only after checking the actual cluster and
# serving Secret. A metadata read can reject missing/mismatched registration;
# the publisher must still verify live UIDs and the current generation itself.
data "aws_secretsmanager_secret" "certificate" {
  count = var.certificate_generation == null || var.staging_certificate ? 0 : 1
  arn   = local.infrastructure.certificate_secret_arn

  lifecycle {
    precondition {
      condition = try(
        !var.staging_certificate && local.infrastructure.region == var.region &&
        can(regex("^arn:aws:secretsmanager:${var.region}:${local.infrastructure.account_id}:secret:tls-certificate-[A-Za-z0-9]{6}$", local.infrastructure.certificate_secret_arn)),
        false
      )
      error_message = "Certificate publication requires the exact trusted store in the deployment account and region."
    }

    postcondition {
      condition = (
        self.arn == local.infrastructure.certificate_secret_arn &&
        length(self.tags) == 8 &&
        lookup(self.tags, "Environment", "") == local.infrastructure.tags.Environment &&
        lookup(self.tags, "Hostname", "") == local.infrastructure.hostname &&
        lookup(self.tags, "ActiveGeneration", "") == var.certificate_generation &&
        lookup(self.tags, "managed-by", "") == "external-secrets" &&
        contains(["empty", "ready"], lookup(self.tags, "ServingBootstrap", "")) &&
        can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", lookup(self.tags, "ClusterUID", ""))) &&
        can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", lookup(self.tags, "ServingSecretUID", ""))) &&
        lookup(self.tags, "BootstrapIntent", "") == "registered:${var.certificate_generation}:${lookup(self.tags, "ClusterUID", "")}:${lookup(self.tags, "ServingSecretUID", "")}:${lookup(self.tags, "ServingBootstrap", "")}"
      )
      error_message = "The certificate store lacks the expected environment, hostname or confirmed generation registration."
    }
  }
}

# Keep the first read available during planning, so the root manifest is known.
# Read the same registration again after the activation refresh on apply;
# reject changes to any binding field, even a different well-formed UID.
data "aws_secretsmanager_secret" "certificate_at_activation" {
  count = local.certificate_candidate_required ? 1 : 0
  arn   = local.infrastructure.certificate_secret_arn

  depends_on = [terraform_data.certificate_activation, terraform_data.certificate_activation_refresh]

  lifecycle {
    postcondition {
      condition = (
        self.arn == data.aws_secretsmanager_secret.certificate[0].arn &&
        length(self.tags) == 8 &&
        self.tags == data.aws_secretsmanager_secret.certificate[0].tags &&
        try(jsondecode(self.policy) == jsondecode(local.certificate_fence), false) &&
        lookup(self.tags, "ActiveGeneration", "") == var.certificate_generation &&
        lookup(self.tags, "BootstrapIntent", "") == "registered:${var.certificate_generation}:${lookup(self.tags, "ClusterUID", "")}:${lookup(self.tags, "ServingSecretUID", "")}:${lookup(self.tags, "ServingBootstrap", "")}" &&
        (!var.certificate_serving_ready || lookup(self.tags, "ServingBootstrap", "") == "ready")
      )
      error_message = "The certificate registration changed after planning. Reverify the generation, bootstrap state, both target UIDs and registration intent before applying."
    }
  }
}

# The retained store authorizes an immutable role ID, so an IAM role recreated
# under the same name cannot silently satisfy the activation check.
data "aws_iam_role" "certificate_at_activation" {
  count = local.certificate_candidate_required ? 1 : 0
  name  = local.certificate_role_name

  depends_on = [terraform_data.certificate_activation, terraform_data.certificate_activation_refresh]

  lifecycle {
    postcondition {
      condition = (
        self.arn == local.certificate_role_arn &&
        self.unique_id == local.infrastructure.certificate_publisher_role_id &&
        try(jsondecode(self.assume_role_policy) == jsondecode(jsonencode({
          Version = "2012-10-17"
          Statement = [{
            Effect    = "Allow"
            Action    = "sts:AssumeRoleWithWebIdentity"
            Principal = { Federated = "arn:aws:iam::${local.infrastructure.account_id}:oidc-provider/${local.certificate_oidc_issuer}" }
            Condition = { StringEquals = {
              "${local.certificate_oidc_issuer}:sub" = "system:serviceaccount:trove:trove-certificate-publisher"
              "${local.certificate_oidc_issuer}:aud" = "sts.amazonaws.com"
            } }
          }]
        })), false)
      )
      error_message = "The live IAM publisher identity differs from the retained fence and infrastructure output."
    }
  }
}

# The values are inserted into YAML without quoting, so each one must stay
# within the characters its kind of value uses.
resource "terraform_data" "site_values" {
  input = local.site_values

  depends_on = [data.aws_secretsmanager_secret.certificate_at_activation, data.aws_iam_role.certificate_at_activation]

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
      condition = (
        var.archive_generation == try(local.infrastructure.archive_generation, null) &&
        (var.archive_generation != null) == (local.recovery_mode == "bounded")
      )
      error_message = "Bounded recovery requires the archive generation that the infrastructure applied; disposable recovery has none."
    }

    precondition {
      condition     = var.recovery_bootstrap == null ? true : var.archive_generation != null && var.archive_generation != var.recovery_bootstrap.source_archive_generation
      error_message = "A restored database archives under another generation than the one it was restored from."
    }

    precondition {
      condition = (
        var.staging_certificate == (local.infrastructure.cluster_name == "trove-tlsrehearsal") &&
        var.staging_certificate == startswith(lower(local.infrastructure.hostname), "tlsrehearsal.") &&
        var.staging_certificate == try(local.infrastructure.tls_rehearsal, false)
      )
      error_message = "The test issuer requires the tlsrehearsal cluster, its dedicated hostname and isolated certificate permissions."
    }

    precondition {
      condition     = !local.certificate_active || local.certificate_candidate_matches
      error_message = "Certificate activation requires the independently selected immutable candidate to match the synchronized root, infrastructure Application, and rendered publisher image. During a restore, the held root and infrastructure Application must have completed their last sync with that candidate. Stage the closed root first."
    }

    precondition {
      condition     = !var.certificate_serving_ready || (local.certificate_active && try(data.aws_secretsmanager_secret.certificate[0].tags.ServingBootstrap == "ready", false))
      error_message = "Consumer activation requires an active trusted generation that the operator registered ready."
    }

    precondition {
      condition = var.certificate_generation == null || var.staging_certificate ? true : try(
        !var.staging_certificate &&
        data.aws_secretsmanager_secret.certificate[0].arn == local.infrastructure.certificate_secret_arn &&
        length(local.infrastructure.sts_endpoint_ips) > 0 &&
        can(regex("^oidc\\.eks\\.${var.region}\\.amazonaws\\.com/id/[A-Za-z0-9]+$", local.certificate_oidc_issuer)) &&
        local.infrastructure.certificate_publisher_generation == var.certificate_generation &&
        local.infrastructure.certificate_publisher_role_arn == local.certificate_role_arn &&
        can(regex("^AROA[A-Z0-9]{17}$", local.infrastructure.certificate_publisher_role_id)) &&
        jsondecode(data.aws_secretsmanager_secret.certificate[0].policy) == jsondecode(local.certificate_fence),
        false
      )
      error_message = "Certificate activation requires the registered store, its dedicated workload role and regional STS endpoint addresses."
    }

    precondition {
      condition = alltrue([
        for name, value in local.site_values :
        contains(local.encoded_site_values, name) || (contains(local.optional_site_values, name) && value == "") || can(regex(endswith(name, "_peers") || name == "default_tags" ? "^[][{}\":,./A-Za-z0-9_ -]+$" : "^[A-Za-z0-9:/.,_-]+$", value))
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
