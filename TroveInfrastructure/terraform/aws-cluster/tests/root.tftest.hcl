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
  mock_data "aws_secretsmanager_secret" {
    defaults = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  mock_data "aws_eks_cluster" {
    defaults = { certificate_authority = [{ data = "Q0E=" }], identity = [{ oidc = [{ issuer = "https://oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE" }] }] }
  }
  mock_data "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e", unique_id = "AROA11111111111111111", assume_role_policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"sts:AssumeRoleWithWebIdentity\",\"Principal\":{\"Federated\":\"arn:aws:iam::111122223333:oidc-provider/oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE\"},\"Condition\":{\"StringEquals\":{\"oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE:sub\":\"system:serviceaccount:trove:trove-certificate-publisher\",\"oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE:aud\":\"sts.amazonaws.com\"}}}]}" }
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
      certificate_secret_arn            = "arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf"
      certificate_publisher_role_arn    = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e"
      certificate_publisher_role_id     = "AROA11111111111111111"
      certificate_publisher_generation  = "generation-1"
      cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-test-cert-manager"
      load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-test-load-balancer-controller"
      artifact_bucket                   = "trove-test-artifacts-20260101"
      backup_bucket                     = "trove-test-backups-20260101"
      trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-trove-db-backup"
      keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-test-keycloak-db-backup"
      artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-artifact-backup"
      artifact_cleanup_role_arn         = "arn:aws:iam::111122223333:role/trove-test-artifact-cleanup"
      backup_alert_role_arn             = "arn:aws:iam::111122223333:role/trove-test-backup-alert"
      backup_alert_topic_arn            = "arn:aws:sns:eu-central-1:111122223333:trove-test-spend-reports"
      load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
      deployment_group                  = "trove-deployment"
      load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
      load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
      storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
      sts_endpoint_ips                  = ["10.20.32.21", "10.20.64.21"]
      secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
      source_identity_keyring_secret    = "source-identity-keyring"
      account_id                        = "111122223333"
      database_operator_role_arn        = "arn:aws:iam::111122223333:role/trove-test-database-operator"
      inference_provider_key_secret     = "inference-provider-key"
      inference_platform_namespace      = "trove-test-inference-platform"
      archive_generation                = "20000000-0000-4000-8000-000000000002"
      tags                              = { Project = "Trove", Environment = "test" }
    }
  }
}

override_data {
  target = data.kubernetes_resource.certificate_candidate["root"]
  values = { object = {
    spec = {
      source = {
        repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
        path           = "TroveInfrastructure/argocd-apps/aws"
        targetRevision = "1111111111111111111111111111111111111111"
        kustomize = { commonAnnotations = {
          "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
          "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
          "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
          "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
          "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
          "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        } }
      }
    }
    status = { sync = { status = "Synced", revision = "1111111111111111111111111111111111111111" } }
  } }
}

override_data {
  target = data.kubernetes_resource.certificate_candidate["infrastructure"]
  values = { object = {
    spec = { source = {
      repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
      path           = "TroveInfrastructure/infrastructure/aws-dev"
      targetRevision = "1111111111111111111111111111111111111111"
      kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
    } }
    status = { sync = { status = "Synced", revision = "1111111111111111111111111111111111111111" } }
  } }
}

override_data {
  target = data.kubernetes_resource.certificate_candidate["publisher"]
  values = { object = { spec = { suspend = true, jobTemplate = { spec = { template = { spec = {
    serviceAccountName = "trove-certificate-publisher"
    containers         = [{ image = "ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", command = ["./TroveServer", "publish-certificate"] }]
  } } } } } } }
}

override_data {
  target = data.kubernetes_resource.certificate_candidate["service_account"]
  values = { object = {
    apiVersion = "v1", kind = "ServiceAccount"
    metadata = {
      name        = "trove-certificate-publisher", namespace = "trove"
      annotations = { "eks.amazonaws.com/role-arn" = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e" }
    }
  } }
}

variables {
  state_bucket       = "trove-test-tofu-state-111122223333"
  region             = "eu-central-1"
  initial_revision   = "1111111111111111111111111111111111111111"
  archive_generation = "20000000-0000-4000-8000-000000000002"
  public_access      = true
  certificate_candidate = {
    revision                  = "1111111111111111111111111111111111111111"
    server_digest             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    web_digest                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    fhir_validator_digest     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
    document_extractor_digest = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
    fhir_validator_identity   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
  }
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
        "TroveInfrastructure/infrastructure/aws-dev", "TroveInfrastructure/apps/closed",
        "Host(`test.trove.example.net`) && PathPrefix(`/api`) && !PathPrefix(`/api/v0/health/ready`)", "Z0123456789EXAMPLE", "eu-central-1",
        "role/trove-test-server", "role/trove-test-secret-reader", "role/trove-test-cert-manager",
        "role/trove-test-load-balancer-controller", "trove-test-artifacts-20260101", "vpc-0a1b2c3d4e5f60718",
        "subnet-0aaaaaaaaaaaaaaaa,subnet-0bbbbbbbbbbbbbbbb", "eipalloc-0aaaaaaaaaaaaaaaa,eipalloc-0bbbbbbbbbbbbbbbb",
        "{\"ipBlock\":{\"cidr\":\"16.0.0.11/32\"}}", "{\"ipBlock\":{\"cidr\":\"10.20.64.21/32\"}}",
        "{\"Environment\":\"test\",\"Project\":\"Trove\"}",
        "s3://trove-test-backups-20260101/databases", "role/trove-test-trove-db-backup",
        "role/trove-test-keycloak-db-backup", "role/trove-test-artifact-backup", "role/trove-test-artifact-cleanup",
        "{\"ipBlock\":{\"cidr\":\"10.20.64.30/32\"}}", "value: \"source-identity-keyring\"",
        "value: \"arn:aws:iam::111122223333:role/trove-test-database-operator\"",
      ] : strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), value)
    ])
    error_message = "The root patches carry every site value."
  }

  assert {
    condition = (
      terraform_data.site_values.input.recovery_mode == "bounded" &&
      !contains(keys(terraform_data.site_values.input), "recovery_window") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "retentionPolicy") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: \"14d\"")
    )
    error_message = "Infrastructure state without a recovery policy selects bounded recovery without a plugin retention rule."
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
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "TroveInfrastructure/infrastructure/aws\n") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "aws-dev")
    )
    error_message = "The patches follow the new overlay."
  }
}

run "archive_generation_requires_independently_applied_matching_state" {
  command = plan
  variables {
    state_bucket       = "trove-dev-tofu-state-111122223333"
    archive_generation = "20000000-0000-4000-8000-000000000001"
  }

  override_data {
    target = data.terraform_remote_state.infrastructure
    values = {
      outputs = {
        cluster_name                      = "trove-dev"
        cluster_endpoint                  = "https://EXAMPLE.gr7.eu-central-1.eks.amazonaws.com"
        region                            = "eu-central-1"
        hostname                          = "dev.trove.example.net"
        vpc_id                            = "vpc-0a1b2c3d4e5f60718"
        hosted_zone_id                    = "Z0123456789EXAMPLE"
        server_role_arn                   = "arn:aws:iam::111122223333:role/trove-dev-server"
        secret_reader_identity            = "arn:aws:iam::111122223333:role/trove-dev-secret-reader"
        certificate_secret_arn            = "arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf"
        certificate_publisher_role_arn    = "arn:aws:iam::111122223333:role/trove-dev-certpub-c21429afce25c451bf09e5f697c5398e"
        certificate_publisher_role_id     = "AROA11111111111111111"
        certificate_publisher_generation  = "generation-1"
        cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-dev-cert-manager"
        load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-dev-load-balancer-controller"
        artifact_bucket                   = "trove-dev-artifacts-20260101"
        backup_bucket                     = "trove-dev-backups-20260101"
        trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-dev-trove-db-backup"
        keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-dev-keycloak-db-backup"
        artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-dev-artifact-backup"
        artifact_cleanup_role_arn         = "arn:aws:iam::111122223333:role/trove-dev-artifact-cleanup"
        backup_alert_role_arn             = "arn:aws:iam::111122223333:role/trove-dev-backup-alert"
        backup_alert_topic_arn            = "arn:aws:sns:eu-central-1:111122223333:trove-dev-spend-reports"
        load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
        deployment_group                  = "trove-deployment"
        load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
        load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
        storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
        sts_endpoint_ips                  = ["10.20.32.21", "10.20.64.21"]
        secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
        source_identity_keyring_secret    = "source-identity-keyring"
        account_id                        = "111122223333"
        database_operator_role_arn        = "arn:aws:iam::111122223333:role/trove-dev-database-operator"
        inference_provider_key_secret     = "inference-provider-key"
        inference_platform_namespace      = "trove-dev-inference-platform"
        tags                              = { Project = "Trove", Environment = "dev" }
        recovery_policy                   = { mode = "bounded", window_days = 14 }
        archive_generation                = "30000000-0000-0000-0000-000000000003"
      }
    }
  }

  expect_failures = [terraform_data.site_values]
}

run "a_restored_database_is_created_from_the_earlier_archive" {
  command = plan
  variables {
    recovery_bootstrap = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }

  assert {
    condition = (
      endswith(terraform_data.site_values.input.infrastructure_components, "\"../components/trove-db-recovery\"]") &&
      terraform_data.site_values.input.trove_db_recovery_source == "trove-db-20000000-0000-4000-8000-000000000001" &&
      terraform_data.site_values.input.keycloak_db_recovery_source == "" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: \"trove-db-20000000-0000-4000-8000-000000000001\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: \"trove-db-20000000-0000-4000-8000-000000000002\"")
    )
    error_message = "The restored database reads the earlier archive and writes the new one."
  }
}

run "both_databases_are_created_from_archives_without_a_generation" {
  command = plan
  variables {
    recovery_bootstrap = { clusters = ["trove-db", "keycloak-db"] }
  }

  assert {
    condition = (
      endswith(terraform_data.site_values.input.infrastructure_components, "\"../components/trove-db-recovery\",\"../components/keycloak-db-recovery\"]") &&
      terraform_data.site_values.input.trove_db_recovery_source == "trove-db" &&
      terraform_data.site_values.input.keycloak_db_recovery_source == "keycloak-db"
    )
    error_message = "Without a source generation, both databases read the archives named after them."
  }
}

run "a_restored_database_needs_a_new_generation" {
  command = plan
  variables {
    recovery_bootstrap = { source_archive_generation = "20000000-0000-4000-8000-000000000002", clusters = ["trove-db"] }
  }

  expect_failures = [terraform_data.site_values]
}

run "recovery_bootstrap_names_known_databases" {
  command = plan
  variables {
    recovery_bootstrap = { clusters = ["other-db"] }
  }

  expect_failures = [var.recovery_bootstrap]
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
      terraform_data.site_values.input.apps_components == "[]" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: {}") &&
      terraform_data.site_values.input.identity_provider_settings == "{}"
    )
    error_message = "Without an identity provider the root adds no component and no realm settings."
  }

  assert {
    condition = (
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "KEYCLOAK_IDENTITY_CLAIM: \"\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "TEAM_INVITATION_DOMAINS: \"\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/identity-claim: \"\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/team-invitation-domains: \"\"")
    )
    error_message = "Without an identity provider team invitations name email addresses, and no domain is listed."
  }

  assert {
    condition = (
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "INITIAL_TEAMS: \"\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/initial-teams-digest: \"${sha256("")}\"")
    )
    error_message = "Without initial teams the server receives an empty list."
  }

  assert {
    condition = (
      terraform_data.site_values.input.directory_settings == "{}" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "\"data\": {}") &&
      !strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "DIRECTORY_") &&
      !strcontains(terraform_data.site_values.input.infrastructure_components, "directory")
    )
    error_message = "Without a directory the server receives no directory settings and the root adds no directory component."
  }
}

run "production_certificate_by_default" {
  assert {
    condition = (
      !strcontains(terraform_data.site_values.input.infrastructure_components, "staging-certificate") &&
      strcontains(terraform_data.site_values.input.infrastructure_components, "certificate-publication") &&
      !strcontains(terraform_data.site_values.input.infrastructure_components, "certificate-issuance") &&
      strcontains(terraform_data.site_values.input.infrastructure_components, "consumers-closed") &&
      terraform_data.site_values.input.apps_overlay == "closed" &&
      terraform_data.site_values.input.public_access == "false" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "true" &&
      length(data.kubernetes_resource.certificate_candidate) == 0 &&
      length(data.aws_secretsmanager_secret.certificate) == 0 &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "components: []")
    )
    error_message = "Without an independently registered generation, the root leaves trusted issuance and publication disabled."
  }
}

run "refuses_the_test_issuer_on_a_trusted_cluster" {
  command = plan

  variables {
    staging_certificate = true
  }

  expect_failures = [terraform_data.site_values]
}

run "directory_reaches_the_server" {
  variables {
    directory = {
      url           = "ldap://directory.example.edu:3389"
      bind_dn       = "cn=trove,ou=applications,dc=example,dc=edu"
      search_base   = "ou=people,dc=example,dc=edu"
      result_fields = ["name"]
    }
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/directory", "../components/certificate-publication", "../components/consumers-closed"] &&
      jsondecode(terraform_data.site_values.input.directory_settings).DIRECTORY_URL == "ldap://directory.example.edu:3389" &&
      jsondecode(terraform_data.site_values.input.directory_settings).DIRECTORY_BIND_PASSWORD_FILE == "/run/secrets/directory/password" &&
      jsondecode(terraform_data.site_values.input.directory_settings).DIRECTORY_RESULT_FIELDS == "name" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "\"data\": ${terraform_data.site_values.input.directory_settings}") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: [{protocol: TCP, port: 3389}]") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/directory-digest: \"${sha256(terraform_data.site_values.input.directory_settings)}\"")
    )
    error_message = "The server receives the directory settings and the password file, the egress policy allows the URL's port, and the pod template changes with the settings."
  }

  assert {
    condition     = !strcontains(jsonencode(terraform_data.site_values.input), "password\":")
    error_message = "No site value holds a directory password."
  }
}

run "initial_teams_reach_the_server" {
  variables {
    initial_teams = [{ name = "Cardiology Lab", administrators = ["jane@example.edu"] }]
  }

  assert {
    condition = (
      jsondecode(jsondecode(terraform_data.site_values.input.initial_teams)) == [{ name = "Cardiology Lab", administrators = ["jane@example.edu"] }] &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "INITIAL_TEAMS: ${terraform_data.site_values.input.initial_teams}") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/initial-teams-digest: \"${sha256(jsondecode(terraform_data.site_values.input.initial_teams))}\"")
    )
    error_message = "The server receives the initial teams as JSON, and its pod template changes with them."
  }
}

run "without_an_inference_provider" {
  assert {
    condition = (
      terraform_data.site_values.input.apps_components == "[]" &&
      terraform_data.site_values.input.inference_provider_settings == "{}" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/inference-routes-digest: \"${sha256("")}\"")
    )
    error_message = "Without an inference provider the apps get no component and no settings."
  }
}

run "inference_provider_reaches_the_server_and_the_operator" {
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
    initial_teams             = [{ name = "Lab", administrators = ["jane@example.edu"] }]
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "gpt-example"
      data_handling_policy = "Requests stay within the institution's agreement with the provider."
    }
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.apps_components) == ["../components/inference-provider"] &&
      jsondecode(jsondecode(terraform_data.site_values.input.inference_provider_settings)["routes.json"]).routes[0].platformAWSSecret == {
        partition = "aws", region = "eu-central-1", accountID = "111122223333", secretNamespace = "trove-test-inference-platform"
      } &&
      jsondecode(jsondecode(terraform_data.site_values.input.inference_provider_settings)["routes.json"]).routes[0].platformTeamIDs == ["96e143f8-bcb0-5dea-9614-309f83667f04"] &&
      jsondecode(terraform_data.site_values.input.inference_provider_settings).INFERENCE_CREDENTIAL_SOURCE == "aws-secrets-manager/eu-central-1/inference-provider-key" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: ${terraform_data.site_values.input.inference_provider_settings}") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "components: [\"../components/inference-provider\"]") &&
      terraform_data.site_values.input.inference_routes_digest == sha256(jsondecode(terraform_data.site_values.input.inference_provider_settings)["routes.json"]) &&
      terraform_data.site_values.input.inference_provider_port == "443" &&
      jsondecode(terraform_data.site_values.input.inference_provider_peers)[0].ipBlock.cidr == "0.0.0.0/0"
    )
    error_message = "The provider's route file, allowance and key source reach the inference provider component, and the server pods follow the route file."
  }
}

run "inference_provider_egress_follows_the_site" {
  variables {
    initial_teams = [{ name = "Lab", administrators = ["jane@example.edu"] }]
    inference_provider = {
      base_url             = "https://gateway.example.edu:8443/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
      egress_cidrs         = ["192.0.2.0/24"]
    }
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.inference_provider_peers) == [{ ipBlock = { cidr = "192.0.2.0/24" } }] &&
      terraform_data.site_values.input.inference_provider_port == "8443" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "value: 8443")
    )
    error_message = "The server's egress to the provider admits the site's address ranges on the endpoint's port."
  }
}

run "inference_provider_needs_initial_teams" {
  command = plan

  variables {
    inference_provider = {
      base_url             = "https://gateway.example.edu/v1"
      model                = "gpt-example"
      data_handling_policy = "Policy"
    }
  }

  expect_failures = [var.inference_provider]
}

run "initial_teams_are_in_the_invitation_domains" {
  command = plan

  variables {
    team_invitation_domains = ["example.edu"]
    initial_teams           = [{ name = "Lab", administrators = ["jane@example.org"] }]
  }

  expect_failures = [var.initial_teams]
}

run "team_invitation_domains_reach_the_server" {
  variables {
    team_invitation_domains = ["example.edu", "med.example.edu"]
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.team_invitation_domains) == "example.edu,med.example.edu" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "TEAM_INVITATION_DOMAINS: \"example.edu,med.example.edu\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/team-invitation-domains: \"example.edu,med.example.edu\"")
    )
    error_message = "The server receives the listed team invitation domains, and its pod template changes with them."
  }
}

run "team_invitation_domains_refuse_patterns" {
  command = plan

  variables {
    team_invitation_domains = ["example.edu", "*.example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_are_lowercase" {
  command = plan

  variables {
    team_invitation_domains = ["Example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_have_two_labels" {
  command = plan

  variables {
    team_invitation_domains = ["example"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_are_at_most_64" {
  command = plan

  variables {
    team_invitation_domains = [for index in range(65) : "domain${index}.example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_have_labels_of_at_most_63_characters" {
  command = plan

  variables {
    team_invitation_domains = ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_refuse_a_leading_hyphen" {
  command = plan

  variables {
    team_invitation_domains = ["-lab.example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
}

run "team_invitation_domains_refuse_a_trailing_hyphen" {
  command = plan

  variables {
    team_invitation_domains = ["lab-.example.edu"]
  }

  expect_failures = [var.team_invitation_domains]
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
      scopes            = ["openid", "email", "profile"]
      identity_claim    = "preferred_username"
      administrators    = ["admin1", "admin.two"]
    }
  }

  assert {
    condition     = jsonencode(local.identity_provider_settings) == jsonencode(jsondecode(file("../modules/identity-provider/tests/identity-provider-settings.json")))
    error_message = "The realm settings are those that the deployment tests expect."
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/identity-provider", "../components/certificate-publication", "../components/consumers-closed"] &&
      terraform_data.site_values.input.identity_provider_settings == jsonencode(local.identity_provider_settings)
    )
    error_message = "With an identity provider the root adds the component and the realm settings."
  }

  assert {
    condition = [
      for mapper in jsondecode(local.identity_provider_settings.IDENTITY_PROVIDER_MAPPERS) :
      [mapper.name, mapper.identityProviderMapper, mapper.config.syncMode]
      ] == [
      ["username", "oidc-username-idp-mapper", "FORCE"],
      ["platform administrators", "oidc-advanced-role-idp-mapper", "FORCE"],
    ]
    error_message = "The username and administrators mappers apply at every sign-in."
  }

  assert {
    condition = (
      jsondecode(local.identity_provider_settings.IDENTITY_PROVIDER_MAPPERS)[0].config.template == "$${CLAIM.preferred_username}" &&
      jsondecode(local.identity_provider_settings.IDENTITY_PROVIDER_MAPPERS)[0].config.target == "LOCAL"
    )
    error_message = "The Keycloak username is the identity claim, without a fallback to another claim."
  }

  assert {
    condition = [
      for claim in jsondecode(jsondecode(local.identity_provider_settings.IDENTITY_PROVIDER_MAPPERS)[1].config.claims) : [claim.key, claim.value]
    ] == [["preferred_username", "^(?:admin1|admin\\.two)$"]]
    error_message = "The administrators mapper matches the listed identities literally."
  }

  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.identity_claim) == "preferred_username" &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "KEYCLOAK_IDENTITY_CLAIM: \"preferred_username\"") &&
      strcontains(join("\n", kubernetes_manifest.root.manifest.spec.source.kustomize.patches[*].patch), "troveplatform.org/identity-claim: \"preferred_username\"")
    )
    error_message = "The server reads team invitation identities from the username claim of researcher tokens, and its pod template changes with the setting."
  }

  assert {
    condition     = !strcontains(jsonencode(kubernetes_manifest.root.manifest), "REPLACE_")
    error_message = "The root carries no placeholder."
  }
}


run "registered_generation_activates_certificate_publication" {
  variables {
    certificate_generation = "generation-1"
  }
  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/certificate-publication", "../components/certificate-issuance", "../components/consumers-closed"] &&
      terraform_data.site_values.input.certificate_generation == "generation-1" &&
      terraform_data.site_values.input.apps_overlay == "closed" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "true"
    )
    error_message = "Only an explicitly registered generation selects trusted publication."
  }
}

run "missing_registration_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}", tags = { Environment = "test", Hostname = "test.trove.example.net" } }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "different_generation_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-2"
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

# A registered empty target enables issuance and the publisher component only.
# The independent operator remains responsible for gating consumer exposure.
run "registered_empty_bootstrap_activates_publication" {
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  assert {
    condition = (
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/certificate-publication", "../components/certificate-issuance", "../components/consumers-closed"] &&
      terraform_data.site_values.input.certificate_generation == "generation-1" &&
      terraform_data.site_values.input.apps_overlay == "closed" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "true"
    )
    error_message = "An independently registered first-use generation selects the issuer and publisher."
  }
}

run "missing_bootstrap_state_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment     = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID      = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        managed-by      = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "invalid_bootstrap_state_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "unknown", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "extra_registration_tag_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets", unexpected = "extra"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "wrong_management_tag_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "other"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "missing_bootstrap_intent_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "pending_bootstrap_intent_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "pending:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "wrong_generation_bootstrap_intent_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-2:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "wrong_cluster_bootstrap_intent_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:cccccccc-cccc-cccc-cccc-cccccccccccc:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "wrong_serving_bootstrap_intent_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:cccccccc-cccc-cccc-cccc-cccccccccccc:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "ready_consumers_stay_internal_without_public_access" {
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
    public_access             = false
  }
  assert {
    condition = (
      terraform_data.site_values.input.apps_overlay == "aws-dev" &&
      terraform_data.site_values.input.public_access == "false" &&
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/certificate-publication", "../components/certificate-issuance", "../components/consumers-internal"] &&
      jsondecode(terraform_data.site_values.input.apps_components) == ["../components/consumers-internal"]
    )
    error_message = "Without public access a ready site runs the consumers without a public route and without the server."
  }
}

run "public_access_never_opens_a_closed_site" {
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "false" &&
      contains(jsondecode(terraform_data.site_values.input.infrastructure_components), "../components/consumers-closed") &&
      !contains(jsondecode(terraform_data.site_values.input.infrastructure_components), "../components/consumers-internal")
    )
    error_message = "Public access requires ready consumers."
  }
}

run "verified_ready_generation_opens_consumers" {
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  assert {
    condition = (
      terraform_data.site_values.input.apps_overlay == "aws-dev" &&
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "false" &&
      jsondecode(terraform_data.site_values.input.infrastructure_components) == ["../components/certificate-publication", "../components/certificate-issuance"]
    )
    error_message = "Only a ready registration with a verified candidate opens consumer traffic and scheduled renewal."
  }
}

run "matching_archive_generation_opens_consumers_with_its_archive_names" {
  variables {
    archive_generation        = "20000000-0000-0000-0000-000000000002"
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }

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
        certificate_secret_arn            = "arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf"
        certificate_publisher_role_arn    = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e"
        certificate_publisher_role_id     = "AROA11111111111111111"
        certificate_publisher_generation  = "generation-1"
        cert_manager_role_arn             = "arn:aws:iam::111122223333:role/trove-test-cert-manager"
        load_balancer_controller_role_arn = "arn:aws:iam::111122223333:role/trove-test-load-balancer-controller"
        artifact_bucket                   = "trove-test-artifacts-20260101"
        backup_bucket                     = "trove-test-backups-20260101"
        trove_db_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-trove-db-backup"
        keycloak_db_backup_role_arn       = "arn:aws:iam::111122223333:role/trove-test-keycloak-db-backup"
        artifact_backup_role_arn          = "arn:aws:iam::111122223333:role/trove-test-artifact-backup"
        artifact_cleanup_role_arn         = "arn:aws:iam::111122223333:role/trove-test-artifact-cleanup"
        backup_alert_role_arn             = "arn:aws:iam::111122223333:role/trove-test-backup-alert"
        backup_alert_topic_arn            = "arn:aws:sns:eu-central-1:111122223333:trove-test-spend-reports"
        load_balancer_subnet_ids          = ["subnet-0aaaaaaaaaaaaaaaa", "subnet-0bbbbbbbbbbbbbbbb"]
        deployment_group                  = "trove-deployment"
        load_balancer_allocation_ids      = ["eipalloc-0aaaaaaaaaaaaaaaa", "eipalloc-0bbbbbbbbbbbbbbbb"]
        load_balancer_addresses           = ["16.0.0.10", "16.0.0.11"]
        storage_endpoint_ips              = ["10.20.32.20", "10.20.32.21", "10.20.64.20", "10.20.64.21"]
        sts_endpoint_ips                  = ["10.20.32.21", "10.20.64.21"]
        secrets_manager_endpoint_ips      = ["10.20.32.30", "10.20.64.30"]
        source_identity_keyring_secret    = "source-identity-keyring"
        account_id                        = "111122223333"
        database_operator_role_arn        = "arn:aws:iam::111122223333:role/trove-test-database-operator"
        inference_provider_key_secret     = "inference-provider-key"
        inference_platform_namespace      = "trove-test-inference-platform"
        tags                              = { Project = "Trove", Environment = "dev" }
        recovery_policy                   = { mode = "bounded", window_days = 14 }
        archive_generation                = "20000000-0000-0000-0000-000000000002"
      }
    }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "dev", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "dev", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }

  assert {
    condition = (
      terraform_data.site_values.input.apps_overlay == "aws-dev" &&
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.archive_generation == "20000000-0000-0000-0000-000000000002"
    )
    error_message = "A named generation that matches the applied infrastructure opens the consumers."
  }

  assert {
    condition = {
      for patch in flatten([
        for entry in kubernetes_manifest.root.manifest.spec.source.kustomize.patches :
        try(yamldecode(entry.patch).spec.source.kustomize.patches, [])
      ]) : patch.target.name => yamldecode(patch.patch)[0].value
      if try(patch.target.kind == "Cluster" && yamldecode(patch.patch)[0].path == "/spec/plugins/0/parameters/serverName", false)
      } == {
      trove-db    = "trove-db-20000000-0000-0000-0000-000000000002"
      keycloak-db = "keycloak-db-20000000-0000-0000-0000-000000000002"
    }
    error_message = "Each database archives under its own name with the generation."
  }
}

run "missing_candidate_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
    certificate_candidate  = null
  }
  expect_failures = [terraform_data.site_values]
}

run "stale_root_candidate_refuses_activation" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "2222222222222222222222222222222222222222"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
      }
      status = { sync = { status = "Synced", revision = "1111111111111111111111111111111111111111" } }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "stale_publisher_image_refuses_activation" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["publisher"]
    values = { object = { spec = { jobTemplate = { spec = { template = { spec = {
      serviceAccountName = "trove-certificate-publisher"
      containers         = [{ image = "ghcr.io/schmiedmayerlab/trove-server@sha256:0000000000000000000000000000000000000000000000000000000000000000", command = ["./TroveServer", "publish-certificate"] }]
    } } } } } } }
  }
  expect_failures = [terraform_data.site_values]
}

run "empty_registration_cannot_open_consumers" {
  command = plan
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}", tags = {
      Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
      ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
      BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
      ServingBootstrap = "empty", managed-by = "external-secrets"
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "stale_non_server_digest_refuses_activation" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = { source = {
        repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
        path           = "TroveInfrastructure/argocd-apps/aws"
        targetRevision = "1111111111111111111111111111111111111111"
        kustomize = { commonAnnotations = {
          "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
          "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
          "troveplatform.org/web-digest"                = "sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
          "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
          "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
          "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        } }
      } }
      status = { sync = { status = "Synced", revision = "1111111111111111111111111111111111111111" } }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "placeholder_candidate_refuses_activation" {
  command = plan
  variables {
    certificate_generation = "generation-1"
    certificate_candidate = {
      revision                  = "1111111111111111111111111111111111111111"
      server_digest             = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
      web_digest                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      fhir_validator_digest     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
      document_extractor_digest = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      fhir_validator_identity   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    }
  }
  expect_failures = [var.certificate_candidate]
}

run "ready_flag_without_generation_refuses_consumer_activation" {
  command = plan
  variables {
    certificate_generation    = null
    certificate_serving_ready = true
  }
  expect_failures = [terraform_data.site_values]
}

run "changed_bootstrap_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "extra_registration_tag_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
        unexpected       = "extra"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "missing_intent_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "changed_intent_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready:extra"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "changed_cluster_uid_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "cccccccc-cccc-cccc-cccc-cccccccccccc"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:cccccccc-cccc-cccc-cccc-cccccccccccc:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "changed_serving_uid_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:cccccccc-cccc-cccc-cccc-cccccccccccc:ready"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "changed_generation_after_plan_refuses_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test"
        Hostname         = "test.trove.example.net"
        ActiveGeneration = "generation-2"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-2:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready"
        managed-by       = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

# Consecutive runs model the operator's transition with one persistent cluster.
run "activation_sequence_closed" {
  variables {
    certificate_generation    = null
    certificate_candidate     = null
    certificate_serving_ready = false
  }
  assert {
    condition = (
      terraform_data.certificate_activation_refresh.input == null &&
      terraform_data.site_values.input.public_access == "false" &&
      length(data.aws_secretsmanager_secret.certificate_at_activation) == 0 &&
      length(data.kubernetes_resource.certificate_candidate) == 0
    )
    error_message = "The closed setup keeps its activation marker without trusted activation reads."
  }
}

run "activation_sequence_issuance_plan" {
  command = plan
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = false
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "false" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "true" &&
      strcontains(terraform_data.site_values.input.infrastructure_components, "certificate-issuance")
    )
    error_message = "Registered empty issuance keeps the consumer and renewal gates closed."
  }
}

run "activation_sequence_issuance_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = false
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-test-deployer\"},\"StringNotLike\":{\"aws:userid\":\"AROA11111111111111111:*\"}}}]}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:empty"
        ServingBootstrap = "empty", managed-by = "external-secrets"
      }
    }
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "false" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "true" &&
      strcontains(terraform_data.site_values.input.infrastructure_components, "certificate-issuance")
    )
    error_message = "Registered empty issuance keeps the consumer and renewal gates closed."
  }
  assert {
    condition = (
      terraform_data.certificate_activation_refresh.input != null &&
      local.certificate_candidate_matches &&
      data.aws_secretsmanager_secret.certificate_at_activation[0].tags.ActiveGeneration == "generation-1"
    )
    error_message = "The in-place activation update refreshes the candidate and registration during apply."
  }
}

run "activation_sequence_ready_plan" {
  command = plan
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "false"
    )
    error_message = "Verified ready registration opens the consumers and renewal."
  }
}

run "activation_sequence_ready_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "false"
    )
    error_message = "Verified ready registration opens the consumers and renewal."
  }
  assert {
    condition = (
      terraform_data.certificate_activation_refresh.input != null &&
      local.certificate_candidate_matches &&
      data.aws_secretsmanager_secret.certificate_at_activation[0].tags.ActiveGeneration == "generation-1"
    )
    error_message = "The in-place activation update refreshes the candidate and registration during apply."
  }
}

run "activation_sequence_ordinary_plan" {
  command = plan
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
    team_invitation_domains   = ["example.edu"]
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "false" &&
      jsondecode(terraform_data.site_values.input.team_invitation_domains) == "example.edu"
    )
    error_message = "An ordinary site update retains the verified ready state."
  }
}

run "activation_sequence_ordinary_apply" {
  command = apply
  variables {
    certificate_generation    = "generation-1"
    certificate_serving_ready = true
    team_invitation_domains   = ["example.edu"]
  }
  assert {
    condition = (
      terraform_data.site_values.input.public_access == "true" &&
      terraform_data.site_values.input.certificate_publisher_suspended == "false" &&
      jsondecode(terraform_data.site_values.input.team_invitation_domains) == "example.edu"
    )
    error_message = "An ordinary site update retains the verified ready state."
  }
  assert {
    condition = (
      terraform_data.certificate_activation_refresh.input != null &&
      local.certificate_candidate_matches &&
      data.aws_secretsmanager_secret.certificate_at_activation[0].tags.ActiveGeneration == "generation-1"
    )
    error_message = "The in-place activation update refreshes the candidate and registration during apply."
  }
}

run "retained_policy_fails_closed_at_planning" {
  command = plan
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = {
      policy = "{}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [terraform_data.site_values]
}

run "retained_policy_change_fails_closed_at_apply" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_secretsmanager_secret.certificate_at_activation[0]
    values = {
      policy = "{}"
      tags = {
        Environment      = "test", Hostname = "test.trove.example.net", ActiveGeneration = "generation-1"
        ClusterUID       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", ServingSecretUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        BootstrapIntent  = "registered:generation-1:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:ready"
        ServingBootstrap = "ready", managed-by = "external-secrets"
      }
    }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate_at_activation]
}

run "recreated_publisher_id_fails_closed_at_apply" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.aws_iam_role.certificate_at_activation[0]
    values = {
      arn                = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e"
      unique_id          = "AROA22222222222222222"
      assume_role_policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"sts:AssumeRoleWithWebIdentity\",\"Principal\":{\"Federated\":\"arn:aws:iam::111122223333:oidc-provider/oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE\"},\"Condition\":{\"StringEquals\":{\"oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE:sub\":\"system:serviceaccount:trove:trove-certificate-publisher\",\"oidc.eks.eu-central-1.amazonaws.com/id/EXAMPLE:aud\":\"sts.amazonaws.com\"}}}]}"
    }
  }
  expect_failures = [data.aws_iam_role.certificate_at_activation]
}

run "stale_publisher_service_account_refuses_activation" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["service_account"]
    values = { object = {
      apiVersion = "v1", kind = "ServiceAccount"
      metadata = {
        name        = "trove-certificate-publisher", namespace = "trove"
        annotations = { "eks.amazonaws.com/role-arn" = "arn:aws:iam::111122223333:role/trove-test-certificate-publisher" }
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "a_held_restore_accepts_the_candidate_out_of_sync" {
  command = apply
  variables {
    certificate_generation = "generation-1"
    recovery_bootstrap     = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { enabled = false }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  assert {
    condition     = local.certificate_candidate_matches && strcontains(terraform_data.site_values.input.infrastructure_components, "certificate-issuance")
    error_message = "A restore applies the cluster stage while it holds sync of the root and the restored databases differ from it."
  }
}

run "a_held_restore_at_another_revision_is_refused" {
  command = apply
  variables {
    certificate_generation = "generation-1"
    recovery_bootstrap     = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "2222222222222222222222222222222222222222"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { enabled = false }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "2222222222222222222222222222222222222222" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "2222222222222222222222222222222222222222" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "2222222222222222222222222222222222222222"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "2222222222222222222222222222222222222222" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "2222222222222222222222222222222222222222" }]
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "a_held_restore_whose_last_sync_deployed_another_revision_is_refused" {
  command = apply
  variables {
    certificate_generation = "generation-1"
    recovery_bootstrap     = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { enabled = false }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "2222222222222222222222222222222222222222" }]
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "a_hold_outside_a_restore_is_refused" {
  command = apply
  variables {
    certificate_generation = "generation-1"
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { enabled = false }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "an_out_of_sync_root_without_a_hold_is_refused" {
  command = apply
  variables {
    certificate_generation = "generation-1"
    recovery_bootstrap     = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { prune = true, selfHeal = true }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}

run "a_held_root_with_a_synchronizing_child_is_refused" {
  command = apply
  variables {
    certificate_generation = "generation-1"
    recovery_bootstrap     = { source_archive_generation = "20000000-0000-4000-8000-000000000001", clusters = ["trove-db"] }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["root"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/argocd-apps/aws"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize = { commonAnnotations = {
            "troveplatform.org/revision"                  = "1111111111111111111111111111111111111111"
            "troveplatform.org/server-digest"             = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "troveplatform.org/web-digest"                = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "troveplatform.org/fhir-validator-digest"     = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "troveplatform.org/document-extractor-digest" = "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "troveplatform.org/fhir-validator-identity"   = "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
          } }
        }
        syncPolicy = { automated = { enabled = false }, syncOptions = ["ServerSideApply=true"] }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  override_data {
    target = data.kubernetes_resource.certificate_candidate["infrastructure"]
    values = { object = {
      spec = {
        source = {
          repoURL        = "https://github.com/SchmiedmayerLab/Trove.git"
          path           = "TroveInfrastructure/infrastructure/aws-dev"
          targetRevision = "1111111111111111111111111111111111111111"
          kustomize      = { images = ["ghcr.io/schmiedmayerlab/trove-server@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] }
        }
        syncPolicy = { automated = { prune = true, selfHeal = true } }
      }
      status = {
        sync    = { status = "OutOfSync", revision = "1111111111111111111111111111111111111111" }
        history = [{ id = 0, revision = "2222222222222222222222222222222222222222" }, { id = 1, revision = "1111111111111111111111111111111111111111" }]
      }
    } }
  }
  expect_failures = [terraform_data.site_values]
}
