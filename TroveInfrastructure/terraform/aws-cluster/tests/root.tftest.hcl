#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Offline checks of the root Application and the project. The providers and the
# ../aws state are mocked; nothing is created.

mock_provider "aws" {
  mock_data "aws_eks_cluster" {
    defaults = { certificate_authority = [{ data = "Q0E=" }] }
  }
}

mock_provider "helm" {}

mock_provider "kubernetes" {}

override_data {
  target = data.terraform_remote_state.infrastructure
  values = {
    outputs = {
      cluster_name                      = "trove-test"
      cluster_endpoint                  = "https://EXAMPLE.gr7.eu-central-1.eks.amazonaws.com"
      region                            = "eu-central-1"
      hostname                          = "test.trove.example.net"
      vpc_id                            = "vpc-0a1b2c3d4e5f60718"
      hosted_zone_id                    = "Z0123456789EXAMPLE"
      server_role_arn                   = "arn:aws:iam::111122223333:role/trove-test-server"
      secret_reader_identity            = "arn:aws:iam::111122223333:role/trove-test-secret-reader"
      cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-test-cert-manager"
      load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-test-load-balancer-controller"
      artifact_bucket                   = "trove-test-artifacts-20260101"
      backup_bucket                     = "trove-test-backups-20260101"
      trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-trove-db-backup"
      keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-test-keycloak-db-backup"
      artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-artifact-backup"
      load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
      deployment_group                  = "trove-deployment"
      load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
      load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
      kubernetes_service_ip             = "172.20.0.1"
      kubernetes_api_private_ips        = ["10.20.32.10", "10.20.64.10"]
      storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
      secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
      source_identity_keyring_secret    = "source-identity-keyring"
      tags                              = { Project = "Trove", Environment = "test" }
    }
  }
}

variables {
  state_bucket     = "trove-test-tofu-state-111122223333"
  region           = "eu-central-1"
  initial_revision = "1111111111111111111111111111111111111111"
}

run "creates_the_root_with_the_site_values" {
  assert {
    condition = (
      helm_release.argocd.version == regex("ARGOCD_CHART_VERSION = \"([0-9.]+)\"", file("../../tools/setup.py"))[0] &&
      helm_release.argocd.namespace == "argocd" &&
      length(helm_release.argocd.values) == 2
    )
    error_message = "Argo CD uses the chart version of tools/setup.py with the shared and AWS values."
  }

  assert {
    condition     = kubernetes_manifest.project.manifest == yamldecode(file("../../argocd-apps/aws/project.yaml"))
    error_message = "The project is the committed AppProject."
  }

  assert {
    condition = (
      kubernetes_manifest.root.manifest.metadata.name == "root-aws" &&
      kubernetes_manifest.root.manifest.spec.project == kubernetes_manifest.project.manifest.metadata.name &&
      kubernetes_manifest.root.manifest.spec.syncPolicy.automated.selfHeal &&
      kubernetes_manifest.root.manifest.spec.source.targetRevision == "1111111111111111111111111111111111111111"
    )
    error_message = "The root is in the project, syncs automatically and starts from the initial revision."
  }

  assert {
    condition = (
      contains(kubernetes_manifest.root.computed_fields, "spec.source.targetRevision") &&
      contains(kubernetes_manifest.root.computed_fields, "spec.source.kustomize.commonAnnotations") &&
      !can(kubernetes_manifest.root.manifest.spec.source.kustomize.commonAnnotations) &&
      kubernetes_manifest.root.manifest.spec.source.kustomize.forceCommonAnnotations
    )
    error_message = "OpenTofu leaves the revision and the annotations to a deployment, which replace the committed placeholders."
  }

  assert {
    condition = alltrue([
      for value in [
        "TroveInfrastructure/infrastructure/aws-dev", "TroveInfrastructure/apps/aws-dev",
        "Host(`test.trove.example.net`) && PathPrefix(`/api`)", "Z0123456789EXAMPLE", "eu-central-1",
        "role/trove-test-server", "role/trove-test-secret-reader", "role/trove-test-cert-manager",
        "role/trove-test-load-balancer-controller", "trove-test-artifacts-20260101", "vpc-0a1b2c3d4e5f60718",
        "subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb", "eipalloc-0aaaaaaaaaaaaaaaa,eipalloc-0bbbbbbbbbbbbbbbb",
        "{\"ipBlock\":{\"cidr\":\"172.20.0.1/32\"}},{\"ipBlock\":{\"cidr\":\"10.20.32.10/32\"}}",
        "{\"ipBlock\":{\"cidr\":\"16.0.0.11/32\"}}", "{\"ipBlock\":{\"cidr\":\"10.20.64.21/32\"}}",
        "{\"Environment\":\"test\",\"Project\":\"Trove\"}",
        "s3://trove-test-backups-20260101/databases", "role/trove-test-trove-db-backup",
        "role/trove-test-keycloak-db-backup", "role/trove-test-artifact-backup",
        "{\"ipBlock\":{\"cidr\":\"10.20.64.30/32\"}}", "value: \"source-identity-keyring\"",
      ] : strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), value)
    ])
    error_message = "The root patches carry every site value."
  }

  assert {
    condition = alltrue([
      for placeholder in ["trove.example.org", "000000000000", "-REPLACE", "REPLACE_", "replace-me", "us-west-2", "192.0.2.", "198.51.100.", "203.0.113.", "DEPLOYMENT_REVISION"] :
      !strcontains(jsonencode(kubernetes_manifest.root.manifest.spec.source), placeholder)
    ])
    error_message = "The root carries no placeholder."
  }
}

run "deployment_group_may_only_get_and_patch_the_root" {
  assert {
    condition = (
      length(kubernetes_role_v1.deployment.rule) == 1 &&
      kubernetes_role_v1.deployment.metadata[0].namespace == "argocd" &&
      kubernetes_role_v1.deployment.rule[0].api_groups == toset(["argoproj.io"]) &&
      kubernetes_role_v1.deployment.rule[0].resources == toset(["applications"]) &&
      kubernetes_role_v1.deployment.rule[0].resource_names == toset(["root-aws"]) &&
      kubernetes_role_v1.deployment.rule[0].verbs == toset(["get", "patch"])
    )
    error_message = "The Role allows get and patch on the root Application and nothing else."
  }

  assert {
    condition = (
      kubernetes_role_binding_v1.deployment.metadata[0].namespace == "argocd" &&
      kubernetes_role_binding_v1.deployment.role_ref[0].name == kubernetes_role_v1.deployment.metadata[0].name &&
      length(kubernetes_role_binding_v1.deployment.subject) == 1 &&
      kubernetes_role_binding_v1.deployment.subject[0].kind == "Group" &&
      kubernetes_role_binding_v1.deployment.subject[0].name == "trove-deployment"
    )
    error_message = "Only the deployment function's group is bound to the Role."
  }
}

# The initial revision and a site value change; the root keeps its first
# revision and only the patches follow the new value.
run "later_applies_change_only_the_site_values" {
  variables {
    initial_revision = "2222222222222222222222222222222222222222"
    overlay          = "aws"
  }

  assert {
    condition     = kubernetes_manifest.root.manifest.spec.source.targetRevision == "1111111111111111111111111111111111111111"
    error_message = "The root keeps the revision it was created with."
  }

  assert {
    condition = (
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "TroveInfrastructure/apps/aws\n") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "aws-dev")
    )
    error_message = "The patches follow the new overlay."
  }
}

run "initial_revision_is_a_commit_hash" {
  command = plan

  variables {
    initial_revision = "main"
  }

  expect_failures = [var.initial_revision]
}

run "refuses_unknown_overlays" {
  command = plan

  variables {
    overlay = "dev"
  }

  expect_failures = [var.overlay]
}

run "local_accounts_without_an_identity_provider" {
  assert {
    condition = (
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "components: []") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: {}") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "data: {}") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "INFERENCE_PLATFORM_ADMIN_ROLE") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "VITE_KEYCLOAK_IDENTITY_PROVIDER") &&
      terraform_data.site_values.input.web_settings == "{}" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/identity-provider: \"\"")
    )
    error_message = "Without an identity provider the root adds no component, no realm settings, no administrator role and no dashboard setting."
  }
}

# identity-provider-settings.json is the expectation of the deployment tests
# (tools/tests/test_deployment.py) for these values.
run "identity_provider_reaches_the_realm_import" {
  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  assert {
    condition     = jsonencode(local.identity_provider_settings) == jsonencode(jsondecode(file("tests/identity-provider-settings.json")))
    error_message = "The realm settings are those that the deployment tests expect."
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/identity-provider"] &&
      terraform_data.site_values.input.server_settings == jsonencode({
        INFERENCE_PLATFORM_ADMIN_ROLE = "trove-platform-admin", KEYCLOAK_IDENTITY_PROVIDER = "institution"
      }) &&
      terraform_data.site_values.input.identity_provider_settings == jsonencode(local.identity_provider_settings) &&
      terraform_data.site_values.input.web_settings == jsonencode({ VITE_KEYCLOAK_IDENTITY_PROVIDER = "institution" }) &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/identity-provider: \"institution\"")
    )
    error_message = "With an identity provider the root adds the component, the realm settings, and the server's and the dashboard's binding."
  }

  assert {
    condition = [
      for mapper in jsondecode(local.identity_provider_settings.IDENTITY_PROVIDER_MAPPERS) :
      [mapper.name, mapper.config.syncMode, jsondecode(mapper.config.claims)[0].key, jsondecode(mapper.config.claims)[0].value]
      ] == [
      ["researcher role", "FORCE", "groups", "^(?:example:researchers|example:lab\\.members)$"],
      ["platform administrators", "FORCE", "preferred_username", "^(?:admin1|admin2)$"],
      ["group /Example Lab/admin", "FORCE", "groups", "^(?:example:lab-admins)$"],
    ]
    error_message = "One mapper per role or group matches the listed values literally at every sign-in."
  }

  assert {
    condition     = !strcontains(jsonencode(kubernetes_manifest.root.manifest), "REPLACE_")
    error_message = "The root carries no placeholder."
  }
}

run "identity_provider_requires_openid" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["email", "profile"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_requires_an_administrator" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = []
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_requires_a_researcher_group" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = []
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_requires_https_endpoints" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "http://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-$(env:KEYCLOAK_USER)"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_vault_references" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example $${vault.other}"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_quotes" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example \"University\""
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_malformed_aliases" {
  command = plan

  variables {
    identity_provider = {
      alias             = "Institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_nested_claims" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "realm.groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_group_paths_without_slash" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "Example Lab" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions_in_group_paths" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example $(env:X)/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions_in_groups" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "profile", "groups"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:$(env:X)"] }
    }
  }

  expect_failures = [var.identity_provider]
}

run "identity_provider_rejects_substitutions_in_scopes" {
  command = plan

  variables {
    identity_provider = {
      alias             = "institution"
      display_name      = "Example University"
      issuer            = "https://idp.example.edu"
      authorization_url = "https://idp.example.edu/authorize"
      token_url         = "https://idp.example.edu/token"
      jwks_url          = "https://idp.example.edu/jwks"
      user_info_url     = "https://idp.example.edu/userinfo"
      client_id         = "trove-example"
      scopes            = ["openid", "email", "$(env:X)"]
      groups_claim      = "groups"
      identity_claim    = "preferred_username"
      researcher_groups = ["example:researchers", "example:lab.members"]
      administrators    = ["admin1", "admin2"]
      groups            = { "/Example Lab/admin" = ["example:lab-admins"] }
    }
  }

  expect_failures = [var.identity_provider]
}
