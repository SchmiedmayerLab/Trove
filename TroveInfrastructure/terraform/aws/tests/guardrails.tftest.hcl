#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Offline checks of the properties the account guardrails depend on. Some
# computed values require mocked apply. Run through tools/test_aws_guardrails.py
# to isolate and clean up the synthetic resources.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }
  mock_data "aws_secretsmanager_secret" {
    defaults = {
      tags   = { Environment = "dev", Hostname = "dev.trove.example.org", managed-by = "external-secrets" }
      policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"FenceCertificateStore\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"secretsmanager:*\",\"Resource\":\"arn:aws:secretsmanager:us-west-2:111122223333:secret:tls-certificate-AbCdEf\",\"Condition\":{\"ArnNotEquals\":{\"aws:PrincipalArn\":\"arn:aws:iam::111122223333:role/trove-dev-deployer\"}}}]}"
    }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-west-2c", "us-west-2a", "us-west-2b"] }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_data "aws_lambda_function" {
    defaults = { reserved_concurrent_executions = -1 }
  }
  mock_data "aws_s3_bucket_policy" {
    defaults = { policy = "{}" }
  }
  mock_data "aws_route53_zone" {
    defaults = { zone_id = "Z0123456789EXAMPLE", arn = "arn:aws:route53:::hostedzone/Z0123456789EXAMPLE" }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { insecure_value = "ami-0123456789abcdef0" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      endpoint              = "https://EXAMPLE.gr7.us-west-2.eks.amazonaws.com"
      certificate_authority = [{ data = "Q0E=" }]
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE" }] }]
    }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111122223333:oidc-provider/oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE" }
  }
  # Deliberately unrelated to the declared workload names. A persistent policy
  # must not take its write exceptions from provider-returned workload ARNs.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/trove-dev-example" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", latest_version = 1 }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { id = "trove-dev-artifacts-example", arn = "arn:aws:s3:::trove-dev-artifacts-example" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-west-2:111122223333:secret:example" }
  }
  mock_resource "aws_security_group" {
    defaults = { id = "sg-0123456789abcdef0" }
  }
  mock_resource "aws_eip" {
    defaults = { public_ip = "198.51.100.10", allocation_id = "eipalloc-0123456789abcdef0" }
  }
}

override_resource {
  target = aws_secretsmanager_secret.inference_provider_key
  values = { arn = "arn:aws:secretsmanager:us-west-2:111122223333:secret:inference-provider-key-AbCdEf" }
}

override_resource {
  target = aws_s3_bucket.backups
  values = { id = "trove-dev-backups-example", arn = "arn:aws:s3:::trove-dev-backups-example" }
}

override_resource {
  target = aws_s3_bucket.recovery_journal
  values = { id = "trove-dev-journal-example", arn = "arn:aws:s3:::trove-dev-journal-example" }
}

variables {
  certificate_secret_arn           = "arn:aws:secretsmanager:us-west-2:111122223333:secret:tls-certificate-AbCdEf"
  certificate_publisher_generation = "generation-1"
  dns_zone_name                    = "trove.example.org"
  api_allowed_cidrs                = ["198.51.100.0/24"]
}

# Plan other environments before the dev fixture creates synthetic state.

run "other_environment" {
  command = plan
  variables {
    environment   = "test"
    dns_zone_name = "Trove.Example.org."
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "test", Hostname = "test.trove.example.org", managed-by = "external-secrets" } }
  }

  assert {
    condition = (
      alltrue([for secret in aws_secretsmanager_secret.deployment : secret.recovery_window_in_days == 7]) &&
      aws_secretsmanager_secret.inference_provider_key.recovery_window_in_days == 7 && output.secret_recovery_window_days == 7
    )
    error_message = "Other environments keep deleted secrets recoverable for a week."
  }

  assert {
    condition = alltrue([
      for role in concat([aws_iam_role.cluster, aws_iam_role.node, aws_iam_role.deploy_function], values(aws_iam_role.workload)) :
      startswith(role.name, "trove-test-") && role.permissions_boundary == "arn:aws:iam::111122223333:policy/trove-test-boundary"
    ]) && aws_eks_cluster.this.name == "trove-test" && output.hostname == "test.trove.example.org"
    error_message = "Names and the boundary follow the environment."
  }
}

run "staging_uses_a_configured_bounded_window" {
  command = plan
  variables {
    environment     = "staging"
    recovery_policy = { mode = "bounded", window_days = 21 }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "staging", Hostname = "staging.trove.example.org", managed-by = "external-secrets" } }
  }


  assert {
    condition     = output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 21
    error_message = "Staging must use the configured bounded recovery window."
  }
}

run "production_defaults_to_bounded_recovery" {
  command = plan
  variables {
    environment = "prod"
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "prod", Hostname = "prod.trove.example.org", managed-by = "external-secrets" } }
  }


  assert {
    condition     = output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 14
    error_message = "Production requires bounded recovery."
  }
}

run "bounded_dev_archive_generation_is_preserved_in_the_state_output" {
  command = plan
  variables {
    archive_generation = "20000000-0000-0000-0000-000000000002"
  }

  assert {
    condition = (
      output.archive_generation == var.archive_generation &&
      output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 14
    )
    error_message = "A bounded development generation must persist the configured archive identity without changing retention."
  }
}

run "archive_generation_requires_bounded_dev" {
  command = plan
  variables {
    archive_generation = "20000000-0000-0000-0000-000000000002"
    recovery_policy    = { mode = "disposable" }
  }

  expect_failures = [var.archive_generation]
}

run "archive_generation_refused_outside_dev" {
  command = plan
  variables {
    environment        = "staging"
    archive_generation = "20000000-0000-0000-0000-000000000002"
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "staging", Hostname = "staging.trove.example.org", managed-by = "external-secrets" } }
  }

  expect_failures = [var.archive_generation]
}

run "disposable_staging_is_invalid" {
  command = plan
  variables {
    environment     = "staging"
    recovery_policy = { mode = "disposable" }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "staging", Hostname = "staging.trove.example.org", managed-by = "external-secrets" } }
  }

  expect_failures = [var.recovery_policy]
}

run "disposable_production_is_invalid" {
  command = plan
  variables {
    environment     = "prod"
    recovery_policy = { mode = "disposable" }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "prod", Hostname = "prod.trove.example.org", managed-by = "external-secrets" } }
  }

  expect_failures = [var.recovery_policy]
}

run "initial_runtime_uses_scoped_deployment_check" {
  command = plan

  assert {
    condition     = output.runtime_enabled && aws_lambda_function.deploy.function_name == "trove-dev-deploy"
    error_message = "Initial provisioning and its spend-stop check use the exact environment function name."
  }
}

run "deploy_function" {
  command = plan

  assert {
    condition = (
      aws_lambda_function.deploy.function_name == "trove-dev-deploy" &&
      aws_lambda_function.deploy.handler == "deploy_function.handler" &&
      aws_lambda_function.deploy.environment[0].variables.CLUSTER_NAME == "trove-dev" &&
      aws_eks_cluster.this.name == "trove-dev" &&
      aws_lambda_function.deploy.environment[0].variables.CLUSTER_ENDPOINT == "https://EXAMPLE.gr7.us-west-2.eks.amazonaws.com" &&
      aws_lambda_function.deploy.vpc_config[0].subnet_ids == toset(aws_subnet.private[*].id)
    )
    error_message = "The account setup lets GitHub invoke trove-ENVIRONMENT-deploy, which runs in the private subnets."
  }

  assert {
    condition     = aws_iam_role.deploy_function.permissions_boundary == "arn:aws:iam::111122223333:policy/trove-dev-boundary"
    error_message = "The function's role carries the permission boundary."
  }

  assert {
    condition = (
      sort(flatten([for statement in jsondecode(aws_iam_role_policy.deploy_function.policy).Statement : statement.Action])) ==
      sort(["logs:CreateLogStream", "logs:PutLogEvents", "ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSubnets", "ec2:DeleteNetworkInterface", "ec2:AssignPrivateIpAddresses", "ec2:UnassignPrivateIpAddresses"])
    )
    error_message = "The function's role has only logging and network interface permissions."
  }

  assert {
    condition = (
      aws_eks_access_entry.deploy_function.type == "STANDARD" &&
      aws_eks_access_entry.deploy_function.kubernetes_groups == toset(["trove-deployment"]) &&
      output.deployment_group == "trove-deployment"
    )
    error_message = "The function's access entry grants no access policy, only the group that ../aws-cluster binds."
  }

  assert {
    condition = (
      aws_vpc_security_group_egress_rule.deploy_function.from_port == 443 &&
      aws_vpc_security_group_egress_rule.deploy_function.to_port == 443 &&
      aws_vpc_security_group_ingress_rule.api_from_deploy_function.referenced_security_group_id == aws_security_group.deploy_function.id
    )
    error_message = "The function reaches HTTPS only, and the cluster admits it to the Kubernetes API."
  }
}

run "development" {
  command = apply

  # Distinct JSON makes the attachment assertions detect swapped policies. The
  # policy statement inputs are checked separately below.
  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  assert {
    condition     = local.tags == { Project = "Trove", Environment = "dev" }
    error_message = "Default tags name the project and environment."
  }

  assert {
    condition = alltrue([
      for role in concat([aws_iam_role.cluster, aws_iam_role.node, aws_iam_role.deploy_function], values(aws_iam_role.workload)) :
      startswith(role.name, "trove-dev-") && role.permissions_boundary == "arn:aws:iam::111122223333:policy/trove-dev-boundary"
    ])
    error_message = "Every role is named trove-dev- and carries the permission boundary."
  }

  assert {
    condition     = aws_iam_role_policy_attachment.workload["ebs-csi/service-role/AmazonEBSCSIDriverPolicy"].policy_arn == "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
    error_message = "The EBS CSI driver role uses the managed policy under its service-role path."
  }

  assert {
    condition     = length(aws_iam_role.session_manager) == 0 && length(aws_instance.session_manager) == 0
    error_message = "The development setting has no Session Manager instance."
  }

  assert {
    condition     = length(aws_eks_cluster.this.enabled_cluster_log_types) == 0
    error_message = "The development setting keeps no control plane logs."
  }

  assert {
    condition = (
      aws_cloudwatch_log_group.cluster.name == "/aws/eks/trove-dev/cluster" &&
      aws_cloudwatch_log_group.cluster.retention_in_days == 7
    )
    error_message = "The log group exists in both settings, so switching back never deletes it while EKS still writes to it."
  }

  assert {
    condition     = alltrue([for secret in aws_secretsmanager_secret.deployment : secret.recovery_window_in_days == 0]) && aws_secretsmanager_secret.inference_provider_key.recovery_window_in_days == 0
    error_message = "The dev deletion window remains zero days for approved retirement."
  }

  assert {
    condition = (
      aws_eks_cluster.this.upgrade_policy[0].support_type == "STANDARD" &&
      aws_eks_cluster.this.control_plane_scaling_config[0].tier == "standard" &&
      length(aws_eks_cluster.this.compute_config) == 0 &&
      aws_eks_cluster.this.version == "1.35"
    )
    error_message = "The cluster uses standard support, the standard tier, no Auto Mode and Kubernetes 1.35."
  }

  assert {
    condition = (
      aws_eks_cluster.this.access_config[0].authentication_mode == "API" &&
      !aws_eks_cluster.this.access_config[0].bootstrap_cluster_creator_admin_permissions &&
      aws_eks_access_entry.provisioning.principal_arn == "arn:aws:iam::111122223333:role/trove-dev-deployer"
    )
    error_message = "Cluster access uses access entries, with one for the provisioning role."
  }

  assert {
    condition = (
      aws_eks_cluster.this.vpc_config[0].endpoint_private_access &&
      aws_eks_cluster.this.vpc_config[0].endpoint_public_access &&
      aws_eks_cluster.this.vpc_config[0].public_access_cidrs == toset(["198.51.100.0/24"])
    )
    error_message = "The development setting has private access and a public endpoint for the listed addresses."
  }

  assert {
    condition = (
      aws_eks_node_group.this.instance_types == tolist(["t3.large"]) &&
      aws_eks_node_group.this.capacity_type == "ON_DEMAND" &&
      aws_eks_node_group.this.ami_type == "AL2023_x86_64_STANDARD" &&
      aws_eks_node_group.this.scaling_config[0].desired_size == 2 &&
      aws_eks_node_group.this.scaling_config[0].max_size == 2
    )
    error_message = "Two on-demand t3.large Amazon Linux 2023 amd64 nodes."
  }

  assert {
    condition = (
      aws_launch_template.nodes.metadata_options[0].http_tokens == "required" &&
      aws_launch_template.nodes.metadata_options[0].http_put_response_hop_limit == 1
    )
    error_message = "Pods cannot reach instance metadata."
  }

  assert {
    condition = alltrue([
      for specification in aws_launch_template.nodes.tag_specifications :
      specification.tags["Project"] == "Trove" && specification.tags["Environment"] == "dev"
    ]) && length(aws_launch_template.nodes.tag_specifications) == 3
    error_message = "Node instances, volumes and interfaces carry the tags."
  }

  assert {
    condition     = jsondecode(aws_eks_addon.after_nodes["aws-ebs-csi-driver"].configuration_values).controller.extraVolumeTags == local.tags
    error_message = "Volumes from the EBS CSI driver carry the tags."
  }

  assert {
    condition = (
      jsondecode(aws_eks_addon.before_nodes["vpc-cni"].configuration_values).enableNetworkPolicy == "false" &&
      jsondecode(aws_eks_addon.before_nodes["vpc-cni"].configuration_values).env.ANNOTATE_POD_IP == "true"
    )
    error_message = "The VPC CNI leaves policy enforcement to Calico and annotates pod addresses."
  }

  assert {
    condition = alltrue([
      for name, workload in local.workloads :
      data.aws_iam_policy_document.workload_trust[name].statement[0].condition == toset([
        { test = "StringEquals", variable = "oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE:sub", values = tolist(["system:serviceaccount:${workload.service_account}"]) },
        { test = "StringEquals", variable = "oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE:aud", values = tolist(["sts.amazonaws.com"]) },
      ])
    ])
    error_message = "Each workload role trusts exactly its service account and audience."
  }

  assert {
    condition = (
      local.workloads.server.service_account == "trove:trove-server" &&
      local.workloads["secret-reader"].service_account == "external-secrets:external-secrets-sa"
    )
    error_message = "The workload roles use the service accounts from AWS.md."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.workload["server"].policy).Statement == [
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketVersioning"], Resource = "arn:aws:s3:::trove-dev-artifacts-example" },
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"], Resource = "arn:aws:s3:::trove-dev-artifacts-example/*" },
      {
        Effect   = "Allow",
        Action   = ["secretsmanager:CreateSecret", "secretsmanager:PutSecretValue", "secretsmanager:GetSecretValue"],
        Resource = "arn:aws:secretsmanager:us-west-2:111122223333:secret:trove-dev-inference-platform-*",
      },
    ]
    error_message = "The server role has exactly the bucket and platform credential permissions from AWS.md."
  }

  assert {
    condition = (
      local.workloads["database-operator"].service_account == "trove:trove-database-operator" &&
      jsondecode(aws_iam_role_policy.workload["database-operator"].policy).Statement == [
        {
          Effect   = "Allow",
          Action   = "secretsmanager:GetSecretValue",
          Resource = "arn:aws:secretsmanager:us-west-2:111122223333:secret:inference-provider-key-AbCdEf",
        },
        {
          Effect   = "Allow",
          Action   = ["secretsmanager:CreateSecret", "secretsmanager:GetSecretValue"],
          Resource = "arn:aws:secretsmanager:us-west-2:111122223333:secret:trove-dev-inference-platform-*",
        },
      ] &&
      !contains(jsondecode(aws_iam_role_policy.workload["secret-reader"].policy).Statement[0].Resource, aws_secretsmanager_secret.inference_provider_key.arn)
    )
    error_message = "The database operator reads the inference provider's key and creates and reads platform credentials; External Secrets cannot read the key."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.workload["secret-reader"].policy).Statement == [
      { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = [for secret in aws_secretsmanager_secret.deployment : secret.arn] },
    ]
    error_message = "The secret reader may only read the deployment secrets."
  }

  assert {
    condition = (
      local.workloads["certificate-publisher"].service_account == "trove:trove-certificate-publisher" &&
      aws_iam_role.workload["certificate-publisher"].permissions_boundary == local.permissions_boundary &&
      aws_iam_role.workload["certificate-publisher"].name == "trove-dev-certpub-${substr(sha256("generation-1:oidc.eks.us-west-2.amazonaws.com/id/EXAMPLE"), 0, 32)}" &&
      jsondecode(aws_iam_role_policy.workload["certificate-publisher"].policy).Statement == [{
        Effect = "Allow",
        Action = ["secretsmanager:DescribeSecret", "secretsmanager:ListSecretVersionIds", "secretsmanager:GetSecretValue",
        "secretsmanager:PutSecretValue", "secretsmanager:UpdateSecretVersionStage"],
        Resource = var.certificate_secret_arn,
        Condition = {
          StringEquals = {
            "aws:ResourceTag/Environment"      = "dev"
            "aws:ResourceTag/Hostname"         = "dev.trove.example.org"
            "aws:ResourceTag/managed-by"       = "external-secrets"
            "aws:ResourceTag/ActiveGeneration" = "generation-1"
          }
          StringLike = {
            "aws:ResourceTag/BootstrapIntent" = ["registered:generation-1:*:empty", "registered:generation-1:*:ready"]
          }
        }
      }] &&
      !contains(keys(aws_secretsmanager_secret.deployment), "tls-certificate") &&
      alltrue([for name, policy in aws_iam_role_policy.workload : name == "certificate-publisher" || !strcontains(policy.policy, "tls-certificate")])
    )
    error_message = "The dedicated publisher may operate only on the explicit retained certificate ARN and cannot change store metadata."
  }

  assert {
    condition = (
      local.workloads["cert-manager"].service_account == "cert-manager:cert-manager" &&
      jsondecode(aws_iam_role_policy.workload["cert-manager"].policy).Statement == [
        { Effect = "Allow", Action = "route53:GetChange", Resource = "arn:aws:route53:::change/*" },
        { Effect = "Allow", Action = "route53:ListResourceRecordSets", Resource = "arn:aws:route53:::hostedzone/Z0123456789EXAMPLE" },
        {
          Effect = "Allow", Action = "route53:ChangeResourceRecordSets", Resource = "arn:aws:route53:::hostedzone/Z0123456789EXAMPLE",
          Condition = { "ForAllValues:StringEquals" = {
            "route53:ChangeResourceRecordSetsRecordTypes"           = ["TXT"]
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = ["_acme-challenge.dev.trove.example.org"]
          } }
        },
      ]
    )
    error_message = "cert-manager may only change the TXT validation record of the hostname in the hosted zone."
  }

  assert {
    condition = (
      !aws_s3_bucket.artifacts.object_lock_enabled &&
      !aws_s3_bucket.artifacts.force_destroy &&
      startswith(aws_s3_bucket.artifacts.bucket_prefix, "trove-dev-") &&
      aws_s3_bucket_public_access_block.artifacts.block_public_acls &&
      aws_s3_bucket_public_access_block.artifacts.block_public_policy &&
      aws_s3_bucket_public_access_block.artifacts.ignore_public_acls &&
      aws_s3_bucket_public_access_block.artifacts.restrict_public_buckets &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.artifacts.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    )
    error_message = "The artifact bucket has no Object Lock, blocks public access and uses SSE-S3."
  }

  assert {
    condition = (
      aws_s3_bucket_policy.artifacts.bucket == aws_s3_bucket.artifacts.id &&
      aws_s3_bucket_policy.artifacts.policy == data.aws_iam_policy_document.artifacts.json &&
      data.aws_iam_policy_document.artifacts.json != data.aws_iam_policy_document.backups.json &&
      length(data.aws_iam_policy_document.artifacts.statement) == 2 &&
      data.aws_iam_policy_document.artifacts.statement[0].sid == "VersioningByProvisioningRoleOnly" &&
      data.aws_iam_policy_document.artifacts.statement[0].actions == toset(["s3:PutBucketVersioning"]) &&
      data.aws_iam_policy_document.artifacts.statement[0].effect == "Deny" &&
      data.aws_iam_policy_document.artifacts.statement[0].resources == toset([aws_s3_bucket.artifacts.arn]) &&
      one(data.aws_iam_policy_document.artifacts.statement[0].condition) == {
        test = "ArnNotEquals", variable = "aws:PrincipalArn", values = tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
      } &&
      data.aws_iam_policy_document.artifacts.statement[1].sid == "TransportSecurity" &&
      data.aws_iam_policy_document.artifacts.statement[1].effect == "Deny" &&
      data.aws_iam_policy_document.artifacts.statement[1].actions == toset(["s3:*"]) &&
      data.aws_iam_policy_document.artifacts.statement[1].resources == toset([aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]) &&
      one(data.aws_iam_policy_document.artifacts.statement[1].condition) == {
        test = "Bool", variable = "aws:SecureTransport", values = tolist(["false"])
      } &&
      alltrue([for statement in data.aws_iam_policy_document.artifacts.statement :
        one(statement.principals).type == "*" && toset(one(statement.principals).identifiers) == toset(["*"])
      ])
    )
    error_message = "The artifact bucket policy denies versioning changes to all except provisioning and denies insecure transport to all."
  }

  assert {
    condition = (
      local.workloads["trove-db-backup"].service_account == "trove:trove-db" &&
      local.workloads["keycloak-db-backup"].service_account == "trove:keycloak-db" &&
      local.workloads["artifact-backup"].service_account == "trove:trove-artifact-backup"
    )
    error_message = "The backup roles trust the service accounts of the two database clusters and of the artifact copy."
  }

  assert {
    condition = alltrue([
      for cluster in ["trove-db", "keycloak-db"] :
      jsondecode(aws_iam_role_policy.workload["${cluster}-backup"].policy).Statement == [
        { Effect = "Allow", Action = "s3:ListBucket", Resource = "arn:aws:s3:::trove-dev-backups-example" },
        {
          Effect   = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"],
          Resource = "arn:aws:s3:::trove-dev-backups-example/databases/${cluster}*"
        },
      ]
    ])
    error_message = "Each database backup role may use only its own prefix of the backup bucket and cannot access the artifact bucket."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.workload["artifact-backup"].policy).Statement == [
      { Effect = "Allow", Action = "s3:ListBucket", Resource = ["arn:aws:s3:::trove-dev-artifacts-example", "arn:aws:s3:::trove-dev-backups-example"] },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "arn:aws:s3:::trove-dev-artifacts-example/*" },
      {
        Effect   = "Allow", Action = ["s3:PutObject", "s3:AbortMultipartUpload"],
        Resource = ["arn:aws:s3:::trove-dev-backups-example/artifacts/*", "arn:aws:s3:::trove-dev-backups-example/keyring-versions/*"]
      },
      { Effect = "Allow", Action = "secretsmanager:DescribeSecret", Resource = "arn:aws:secretsmanager:us-west-2:111122223333:secret:example" },
    ]
    error_message = "The artifact copy role only reads the artifact bucket, adds copies and keyring version records to the backup bucket and reads the keyring's metadata."
  }

  assert {
    condition = (
      local.workloads["artifact-cleanup"].service_account == "trove:trove-artifact-cleanup" &&
      local.workloads["artifact-cleanup"].managed == [] &&
      jsondecode(aws_iam_role_policy.workload["artifact-cleanup"].policy).Statement == [
        { Effect = "Allow", Action = "s3:GetBucketVersioning", Resource = "arn:aws:s3:::trove-dev-artifacts-example" },
        {
          Effect    = "Allow", Action = "s3:ListBucket", Resource = "arn:aws:s3:::trove-dev-artifacts-example",
          Condition = { StringLike = { "s3:prefix" = ["study-export-archives/*", "derived/*"] } }
        },
        {
          Effect = "Allow", Action = "s3:DeleteObject",
          Resource = [
            "arn:aws:s3:::trove-dev-artifacts-example/artifacts/*",
            "arn:aws:s3:::trove-dev-artifacts-example/study-export-archives/*",
            "arn:aws:s3:::trove-dev-artifacts-example/derived/*",
          ]
        },
      ] &&
      aws_iam_role.workload["artifact-cleanup"].name == "trove-dev-artifact-cleanup" &&
      aws_iam_role.workload["artifact-cleanup"].permissions_boundary == aws_iam_role.workload["server"].permissions_boundary
    )
    error_message = "The cleanup role trusts its CronJob's service account and may only check versioning, list the cleaned prefixes and delete in them."
  }

  assert {
    condition = alltrue([
      for name, policy in aws_iam_role_policy.workload :
      !strcontains(policy.policy, "trove-dev-backups-example") if !contains(local.backup_workloads, name)
    ])
    error_message = "No role except the backup roles, the server role included, has access to the backup bucket."
  }

  assert {
    condition = (
      output.recovery_journal_bucket == "trove-dev-journal-example" &&
      output.recovery_journal_bucket != output.artifact_bucket && output.recovery_journal_bucket != output.backup_bucket &&
      !aws_s3_bucket.recovery_journal.force_destroy &&
      aws_s3_bucket_public_access_block.recovery_journal.block_public_acls &&
      aws_s3_bucket_public_access_block.recovery_journal.block_public_policy &&
      aws_s3_bucket_public_access_block.recovery_journal.ignore_public_acls &&
      aws_s3_bucket_public_access_block.recovery_journal.restrict_public_buckets &&
      one(aws_s3_bucket_ownership_controls.recovery_journal.rule).object_ownership == "BucketOwnerEnforced" &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.recovery_journal.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      one(aws_s3_bucket_versioning.recovery_journal.versioning_configuration).status == "Enabled" &&
      aws_s3_bucket_policy.recovery_journal.bucket == output.recovery_journal_bucket &&
      aws_s3_bucket_policy.recovery_journal.policy == data.aws_iam_policy_document.recovery_journal.json &&
      alltrue([for policy in aws_iam_role_policy.workload : !strcontains(policy.policy, "trove-dev-journal-example")])
    )
    error_message = "The separate versioned and encrypted journal is owner-controlled and all workload access is closed by default."
  }

  assert {
    condition = (
      length(data.aws_iam_policy_document.recovery_journal.statement) == 8 &&
      alltrue([for statement in data.aws_iam_policy_document.recovery_journal.statement : statement.effect == "Deny"]) &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : one(statement.condition).values if statement.sid == "JournalPrincipalsOnly"]) == tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"]) &&
      length(one([for statement in data.aws_iam_policy_document.recovery_journal.statement : statement.condition if statement.sid == "JournalWritesByActiveWriterOnly"])) == 0 &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : statement.actions if statement.sid == "NoHistoryDeletion"]) == toset(["s3:DeleteObject", "s3:DeleteObjectVersion", "s3:ReplicateDelete", "s3:ReplicateObject"]) &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : one(statement.condition).values if statement.sid == "ConditionalCreateOnly"]) == tolist(["*"]) &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : one(statement.condition).values if statement.sid == "AES256WritesOnly"]) == tolist(["AES256"]) &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : one(statement.condition).variable if statement.sid == "NoCopiedObjects"]) == "s3:x-amz-copy-source"
    )
    error_message = "Journal history cannot be written, overwritten or deleted before activation, and conditional encrypted PUT is mandatory."
  }

  assert {
    condition = (
      !aws_s3_bucket.backups.object_lock_enabled &&
      !aws_s3_bucket.backups.force_destroy &&
      startswith(aws_s3_bucket.backups.bucket_prefix, "trove-dev-backups-") &&
      aws_s3_bucket_public_access_block.backups.block_public_acls &&
      aws_s3_bucket_public_access_block.backups.block_public_policy &&
      aws_s3_bucket_public_access_block.backups.ignore_public_acls &&
      aws_s3_bucket_public_access_block.backups.restrict_public_buckets &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.backups.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      one(aws_s3_bucket_versioning.backups.versioning_configuration).status == "Enabled" &&
      length(aws_s3_bucket_lifecycle_configuration.backups.rule) == 1 &&
      alltrue([for rule in aws_s3_bucket_lifecycle_configuration.backups.rule :
        rule.id == "abort-incomplete-uploads" && rule.status == "Enabled" &&
        length(rule.expiration) == 0 && length(rule.noncurrent_version_expiration) == 0 &&
        length(rule.transition) == 0 && length(rule.noncurrent_version_transition) == 0 &&
        one(rule.abort_incomplete_multipart_upload).days_after_initiation == 7
      ])
    )
    error_message = "The private encrypted backup bucket expires only incomplete uploads after seven days."
  }

  assert {
    condition = (
      aws_s3_bucket_policy.backups.bucket == aws_s3_bucket.backups.id &&
      aws_s3_bucket_policy.backups.policy == data.aws_iam_policy_document.backups.json &&
      length(data.aws_iam_policy_document.backups.statement) == 3 &&
      data.aws_iam_policy_document.backups.statement[0].sid == "WritesByBackupRolesOnly" &&
      data.aws_iam_policy_document.backups.statement[0].effect == "Deny" &&
      data.aws_iam_policy_document.backups.statement[0].actions == toset(["s3:PutObject", "s3:AbortMultipartUpload"]) &&
      data.aws_iam_policy_document.backups.statement[0].resources == toset(["${aws_s3_bucket.backups.arn}/*"]) &&
      one(data.aws_iam_policy_document.backups.statement[0].condition) == {
        test = "ArnNotEquals", variable = "aws:PrincipalArn", values = tolist([
          "arn:aws:iam::111122223333:role/trove-dev-deployer",
          "arn:aws:iam::111122223333:role/trove-dev-trove-db-backup",
          "arn:aws:iam::111122223333:role/trove-dev-keycloak-db-backup",
          "arn:aws:iam::111122223333:role/trove-dev-artifact-backup",
        ])
      } &&
      data.aws_iam_policy_document.backups.statement[1].sid == "VersionDeletionByProvisioningRoleOnly" &&
      data.aws_iam_policy_document.backups.statement[1].actions == toset(["s3:DeleteObject", "s3:DeleteObjectVersion"]) &&
      data.aws_iam_policy_document.backups.statement[1].effect == "Deny" &&
      data.aws_iam_policy_document.backups.statement[1].resources == toset(["${aws_s3_bucket.backups.arn}/*"]) &&
      one(data.aws_iam_policy_document.backups.statement[1].condition) == {
        test = "ArnNotEquals", variable = "aws:PrincipalArn", values = tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
      } &&
      data.aws_iam_policy_document.backups.statement[2].sid == "TransportSecurity" &&
      data.aws_iam_policy_document.backups.statement[2].effect == "Deny" &&
      data.aws_iam_policy_document.backups.statement[2].actions == toset(["s3:*"]) &&
      data.aws_iam_policy_document.backups.statement[2].resources == toset([aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]) &&
      one(data.aws_iam_policy_document.backups.statement[2].condition) == {
        test = "Bool", variable = "aws:SecureTransport", values = tolist(["false"])
      } &&
      alltrue([for statement in data.aws_iam_policy_document.backups.statement :
        one(statement.principals).type == "*" && toset(one(statement.principals).identifiers) == toset(["*"])
      ])
    )
    error_message = "Only the backup roles and the provisioning role may write the backup bucket, only the provisioning role may delete versions, and every request uses TLS."
  }

  assert {
    condition = (
      toset(local.backup_workloads) == toset(["trove-db-backup", "keycloak-db-backup", "artifact-backup"]) &&
      alltrue([for name in local.backup_workloads :
        aws_iam_role.workload[name].path == "/" &&
        aws_iam_role.workload[name].name == "trove-dev-${name}" &&
        contains(one(data.aws_iam_policy_document.backups.statement[0].condition).values,
        "arn:aws:iam::111122223333:role/${aws_iam_role.workload[name].name}") &&
        !contains(one(data.aws_iam_policy_document.backups.statement[0].condition).values, aws_iam_role.workload[name].arn)
      ])
    )
    error_message = "The exact backup role ARNs follow the root role path and declared names, independently of unrelated provider-returned ARNs."
  }

  assert {
    condition = (
      aws_vpc_endpoint.interface["s3"].policy == data.aws_iam_policy_document.s3_endpoint.json &&
      [for statement in data.aws_iam_policy_document.s3_endpoint.statement : statement.resources] == [
        toset([
          "arn:aws:s3:::trove-dev-artifacts-example", "arn:aws:s3:::trove-dev-artifacts-example/*",
          "arn:aws:s3:::trove-dev-backups-example", "arn:aws:s3:::trove-dev-backups-example/*",
          "arn:aws:s3:::trove-dev-journal-example", "arn:aws:s3:::trove-dev-journal-example/*",
        ]),
        toset(["arn:aws:s3:::prod-us-west-2-starport-layer-bucket/*"]),
      ] &&
      data.aws_iam_policy_document.s3_endpoint.statement[1].actions == toset(["s3:GetObject"])
    )
    error_message = "The S3 endpoint admits only the deployment's buckets and the ECR image layers."
  }

  assert {
    condition = toset(keys(aws_secretsmanager_secret.deployment)) == toset([
      "server-db-credentials", "server-runtime-db-credentials", "server-cleanup-db-credentials", "keycloak-db-credentials",
      "keycloak-admin-credentials", "server-credentials", "source-identity-keyring", "identity-provider-credentials",
      "inference-keyring", "directory-credentials",
    ]) && alltrue([for name, secret in aws_secretsmanager_secret.deployment : secret.name == name]) && aws_secretsmanager_secret.inference_provider_key.name == "inference-provider-key"
    error_message = "The eleven secret containers retain their existing names."
  }

  assert {
    condition = (
      aws_route53_record.hostname.name == "dev.trove.example.org" &&
      aws_route53_record.hostname.zone_id == "Z0123456789EXAMPLE" &&
      length(aws_eip.load_balancer) == 2
    )
    error_message = "The hostname record is in the existing zone and points at two addresses."
  }

  assert {
    condition = (
      length(aws_subnet.private) == 2 &&
      toset(aws_subnet.private[*].availability_zone) == toset(["us-west-2a", "us-west-2b"]) &&
      length(aws_vpc_endpoint.interface) == 3 &&
      aws_vpc_endpoint.interface["s3"].dns_options[0].private_dns_only_for_inbound_resolver_endpoint == false
    )
    error_message = "Two zones, one NAT gateway and three interface endpoints with private DNS."
  }

  assert {
    condition = alltrue([
      output.runtime_enabled == true,
      output.runtime_access_fenced == false,
      output.cluster_name == "trove-dev",
      output.cluster_endpoint != null,
      output.load_balancer_addresses == ["198.51.100.10", "198.51.100.10"],
      output.secret_reader_identity != null,
      output.credentials_command == "aws eks update-kubeconfig --region us-west-2 --name trove-dev --alias trove-dev",
      output.kubernetes_service_ip == "172.20.0.1",
      output.hostname == "dev.trove.example.org",
      output.port_forward_command == null,
      output.backup_bucket == "trove-dev-backups-example",
      output.artifact_bucket == "trove-dev-artifacts-example",
      output.trove_db_backup_role_arn != null,
      output.keycloak_db_backup_role_arn != null,
      output.artifact_backup_role_arn != null,
      output.artifact_cleanup_role_arn != null,
      output.source_identity_keyring_secret == "source-identity-keyring",
      output.account_id == "111122223333",
      output.database_operator_role_arn != null,
      output.inference_provider_key_secret == "inference-provider-key",
      output.inference_platform_namespace == "trove-dev-inference-platform",
      output.secret_recovery_window_days == 0,
      output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 14,
    ])
    error_message = "The shared and site outputs are set."
  }
}

run "bound_journal_candidate_has_exact_namespace" {
  command = plan

  variables {
    recovery_journal_binding = {
      environment_id     = "10000000-0000-0000-0000-000000000001"
      dataset_generation = "20000000-0000-0000-0000-000000000002"
    }
  }

  assert {
    condition = (
      local.recovery_journal_prefix == "recovery-journal/10000000-0000-0000-0000-000000000001/20000000-0000-0000-0000-000000000002/" &&
      [for statement in jsondecode(aws_iam_role_policy.workload["server"].policy).Statement : statement if strcontains(jsonencode(statement), "trove-dev-journal-example")] == [
        {
          Effect    = "Allow", Action = "s3:ListBucket", Resource = "arn:aws:s3:::trove-dev-journal-example",
          Condition = { StringEquals = { "s3:prefix" = local.recovery_journal_prefix } }
        },
        {
          Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"],
          Resource = [
            "arn:aws:s3:::trove-dev-journal-example/${local.recovery_journal_prefix}reservations/*",
            "arn:aws:s3:::trove-dev-journal-example/${local.recovery_journal_prefix}results/*",
          ]
        },
      ] &&
      alltrue([for name, policy in aws_iam_role_policy.workload : !strcontains(policy.policy, "trove-dev-journal-example") if name != "server"]) &&
      !strcontains(aws_iam_role_policy.workload["server"].policy, "trove-dev-backups-example")
    )
    error_message = "Only the server can conditionally create or read exact journal record prefixes and list the bound generation."
  }

  assert {
    condition = (
      length(data.aws_iam_policy_document.recovery_journal.statement) == 10 &&
      toset(one([for statement in data.aws_iam_policy_document.recovery_journal.statement : one(statement.condition).values if statement.sid == "JournalPrincipalsOnly"])) == toset(["arn:aws:iam::111122223333:role/trove-dev-deployer", "arn:aws:iam::111122223333:role/trove-dev-server"]) &&
      one([for statement in data.aws_iam_policy_document.recovery_journal.statement : statement.not_actions if statement.sid == "WriterOperationsOnly"]) == toset(["s3:GetObject", "s3:PutObject", "s3:ListBucket"])
    )
    error_message = "The persistent policy excludes other identities and prohibits the writer from changing journal history or settings."
  }
}

run "bound_journal_is_closed_when_runtime_fenced" {
  command = plan

  variables {
    runtime_access_fenced = true
    recovery_journal_binding = {
      environment_id     = "10000000-0000-0000-0000-000000000001"
      dataset_generation = "20000000-0000-0000-0000-000000000002"
    }
  }

  assert {
    condition = (
      !local.recovery_journal_open &&
      length(data.aws_iam_policy_document.recovery_journal.statement) == 8 &&
      alltrue([for policy in aws_iam_role_policy.workload : !strcontains(policy.policy, "trove-dev-journal-example")])
    )
    error_message = "A runtime fence removes all journal workload access even with an existing binding."
  }
}

run "invalid_journal_prefix_is_refused" {
  command = plan

  variables {
    recovery_journal_binding = {
      environment_id     = "*"
      dataset_generation = "20000000-0000-0000-0000-000000000002"
    }
  }

  expect_failures = [var.recovery_journal_binding]
}

run "disposable_journal_binding_is_refused" {
  command = plan

  variables {
    recovery_policy = { mode = "disposable" }
    recovery_journal_binding = {
      environment_id     = "10000000-0000-0000-0000-000000000001"
      dataset_generation = "20000000-0000-0000-0000-000000000002"
    }
  }

  expect_failures = [var.recovery_journal_binding]
}

run "production_journal_binding_is_refused" {
  command = plan

  variables {
    environment = "prod"
    recovery_journal_binding = {
      environment_id     = "10000000-0000-0000-0000-000000000001"
      dataset_generation = "20000000-0000-0000-0000-000000000002"
    }
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "prod", Hostname = "prod.trove.example.org", managed-by = "external-secrets" } }
  }

  expect_failures = [var.recovery_journal_binding]
}

run "plan_shows_a_blocked_deploy_function" {
  command = plan

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_lambda_function.deploy
    values = { reserved_concurrent_executions = 0 }
  }

  expect_failures = [check.deploy_function_not_blocked]
}

run "production" {
  command = plan

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  variables {
    api_access        = "production"
    api_allowed_cidrs = []
  }

  assert {
    condition = (
      aws_eks_cluster.this.vpc_config[0].endpoint_private_access &&
      !aws_eks_cluster.this.vpc_config[0].endpoint_public_access
    )
    error_message = "The production setting has private access only."
  }

  assert {
    condition = (
      aws_iam_role.session_manager[0].name == "trove-dev-session-manager" &&
      aws_iam_role.session_manager[0].permissions_boundary == "arn:aws:iam::111122223333:policy/trove-dev-boundary" &&
      aws_iam_instance_profile.session_manager[0].name == "trove-dev-session-manager"
    )
    error_message = "The Session Manager role and profile follow the naming and boundary rules."
  }

  assert {
    condition = (
      aws_instance.session_manager[0].instance_type == "t3.micro" &&
      !aws_instance.session_manager[0].associate_public_ip_address &&
      aws_instance.session_manager[0].metadata_options[0].http_tokens == "required" &&
      aws_instance.session_manager[0].credit_specification[0].cpu_credits == "standard" &&
      aws_instance.session_manager[0].volume_tags == tomap(merge(local.tags, { Name = "trove-dev-session-manager" }))
    )
    error_message = "The Session Manager instance is small, private and tagged."
  }

  assert {
    condition = (
      aws_eks_cluster.this.enabled_cluster_log_types == toset(["audit", "authenticator"]) &&
      aws_cloudwatch_log_group.cluster.name == "/aws/eks/trove-dev/cluster" &&
      aws_cloudwatch_log_group.cluster.retention_in_days == 7
    )
    error_message = "The production setting keeps audit and authenticator logs for a week."
  }

  assert {
    condition     = aws_eks_access_entry.provisioning.principal_arn == "arn:aws:iam::111122223333:role/trove-dev-deployer"
    error_message = "The provisioning role keeps its access entry."
  }

  assert {
    condition     = startswith(output.port_forward_command, "aws ssm start-session")
    error_message = "The port forward command is available."
  }
}

run "staging_keeps_trusted_tls_and_a_custom_hostname" {
  command = plan
  variables {
    environment = "staging"
    hostname    = "preview.trove.example.org"
  }

  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "staging", Hostname = "preview.trove.example.org", managed-by = "external-secrets" } }
  }

  assert {
    condition = (
      !output.tls_rehearsal && output.hostname == "preview.trove.example.org" &&
      jsondecode(aws_iam_role_policy.workload["certificate-publisher"].policy).Statement[0].Resource == var.certificate_secret_arn
    )
    error_message = "Trove staging uses the same persistent certificate path as development and production."
  }
}

run "staging_refuses_the_rehearsal_hostname" {
  command = plan

  variables {
    environment = "staging"
    hostname    = "TLSREHEARSAL.trove.example.org."
  }

  expect_failures = [var.hostname]
}

run "tls_rehearsal_has_no_platform_certificate_access" {
  command = plan
  variables {
    environment                      = "tlsrehearsal"
    certificate_secret_arn           = null
    certificate_publisher_generation = null
  }

  assert {
    condition = (
      output.tls_rehearsal && output.hostname == "tlsrehearsal.trove.example.org" &&
      !contains(keys(aws_iam_role.workload), "certificate-publisher") &&
      length(data.aws_secretsmanager_secret.certificate) == 0 &&
      alltrue([for policy in aws_iam_role_policy.workload : !strcontains(policy.policy, "tls-certificate")]) &&
      jsondecode(aws_iam_role_policy.workload["secret-reader"].policy).Statement == [
        { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = [for secret in aws_secretsmanager_secret.deployment : secret.arn] },
      ]
    )
    error_message = "The TLS rehearsal reads only deployment secrets and solves challenges on its own hostname."
  }
}

run "tls_rehearsal_refuses_a_hostname_override" {
  command = plan

  variables {
    environment                      = "tlsrehearsal"
    certificate_secret_arn           = null
    certificate_publisher_generation = null
    hostname                         = "dev.trove.example.org"
  }

  expect_failures = [var.hostname]
}

run "kubernetes_version_below_1_35" {
  command = plan

  variables {
    kubernetes_version = "1.34"
  }

  expect_failures = [var.kubernetes_version]
}

run "development_needs_allowed_addresses" {
  command = plan

  variables {
    api_allowed_cidrs = []
  }

  expect_failures = [var.api_allowed_cidrs]
}

run "public_endpoint_is_never_open_to_all" {
  command = plan

  variables {
    api_allowed_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }

  expect_failures = [var.api_allowed_cidrs]
}

run "secret_recovery_window_is_bounded" {
  command = plan

  variables {
    secret_recovery_window_days = 3
  }

  expect_failures = [var.secret_recovery_window_days]
}

run "disposable_dev_retains_existing_storage_and_keys" {
  command = plan

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  variables {
    recovery_policy = { mode = "disposable" }
  }

  assert {
    condition = (
      output.recovery_policy.mode == "disposable" && output.recovery_policy.window_days == null &&
      !aws_s3_bucket.backups.force_destroy &&
      one(aws_s3_bucket_versioning.backups.versioning_configuration).status == "Enabled" &&
      alltrue([for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : length(rule.noncurrent_version_expiration) == 0 && length(rule.expiration) == 0]) &&
      aws_secretsmanager_secret.deployment["source-identity-keyring"].name == "source-identity-keyring" &&
      aws_secretsmanager_secret.deployment["inference-keyring"].name == "inference-keyring" &&
      output.backup_bucket == "trove-dev-backups-example"
    )
    error_message = "Disposable mode changes the recovery policy while keeping the existing versioned backup bucket and key resources."
  }
}

run "disposable_with_a_window_is_invalid" {
  command = plan
  variables {
    recovery_policy = { mode = "disposable", window_days = 7 }
  }
  expect_failures = [var.recovery_policy]
}

run "bounded_without_a_window_is_invalid" {
  command = plan
  variables {
    recovery_policy = { mode = "bounded" }
  }
  expect_failures = [var.recovery_policy]
}

run "bounded_with_zero_days_is_invalid" {
  command = plan
  variables {
    recovery_policy = { mode = "bounded", window_days = 0 }
  }
  expect_failures = [var.recovery_policy]
}

run "bounded_with_fractional_days_is_invalid" {
  command = plan
  variables {
    recovery_policy = { mode = "bounded", window_days = 1.5 }
  }
  expect_failures = [var.recovery_policy]
}

run "unknown_recovery_mode_is_invalid" {
  command = plan
  variables {
    recovery_policy = { mode = "unknown", window_days = 14 }
  }
  expect_failures = [var.recovery_policy]
}

run "certificate_refuses_wildcard" {
  command = plan
  variables {
    certificate_secret_arn = "arn:aws:secretsmanager:us-west-2:111122223333:secret:tls-certificate-??????"
  }
  expect_failures = [var.certificate_secret_arn]
}

run "certificate_refuses_wrong_account" {
  command = plan
  variables {
    certificate_secret_arn = "arn:aws:secretsmanager:us-west-2:999999999999:secret:tls-certificate-AbCdEf"
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "certificate_refuses_wrong_metadata" {
  command = plan
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "staging", Hostname = "dev.trove.example.org", managed-by = "external-secrets" } }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "certificate_refuses_wrong_region" {
  command = plan
  variables {
    certificate_secret_arn = "arn:aws:secretsmanager:eu-central-1:111122223333:secret:tls-certificate-AbCdEf"
  }
  expect_failures = [var.certificate_secret_arn]
}

run "certificate_refuses_wrong_hostname" {
  command = plan
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "dev", Hostname = "staging.trove.example.org", managed-by = "external-secrets" } }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "rehearsal_refuses_trusted_store_arn" {
  command = plan
  variables {
    environment                      = "tlsrehearsal"
    certificate_publisher_generation = null
  }
  expect_failures = [var.certificate_secret_arn]
}

run "certificate_refuses_wrong_management_tag" {
  command = plan
  override_data {
    target = data.aws_secretsmanager_secret.certificate[0]
    values = { tags = { Environment = "dev", Hostname = "dev.trove.example.org", managed-by = "other" } }
  }
  expect_failures = [data.aws_secretsmanager_secret.certificate]
}

run "fenced_runtime_rejects_invalid_hostname" {
  command = plan

  variables {
    runtime_access_fenced = true
    hostname              = "dev.outside.example.org"
  }

  expect_failures = [var.hostname]
}

run "runtime_off_requires_fence" {
  command = plan

  variables {
    runtime_enabled = false
  }

  expect_failures = [var.runtime_enabled]
}

run "runtime_fenced" {
  command = apply

  variables {
    runtime_access_fenced = true
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  assert {
    condition = (
      output.runtime_enabled && output.runtime_access_fenced &&
      aws_route53_record.hostname == null && aws_eks_access_entry.deploy_function == null &&
      aws_eks_access_entry.provisioning.principal_arn == "arn:aws:iam::111122223333:role/trove-dev-deployer" &&
      aws_eks_access_policy_association.provisioning.policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy" &&
      output.cluster_endpoint != null && output.deployment_group == "trove-deployment" &&
      length(data.aws_s3_bucket_policy.runtime_fence) == 0
    )
    error_message = "Fencing the running runtime withholds public DNS and automated deployment access while keeping provisioning access and the cluster outputs."
  }

  assert {
    condition = (
      output.artifact_bucket == "trove-dev-artifacts-example" && output.backup_bucket == "trove-dev-backups-example" &&
      output.recovery_journal_bucket == "trove-dev-journal-example" &&
      aws_s3_bucket_policy.artifacts.bucket == output.artifact_bucket && aws_s3_bucket_policy.backups.bucket == output.backup_bucket &&
      aws_s3_bucket_policy.artifacts.policy == data.aws_iam_policy_document.artifacts.json &&
      aws_s3_bucket_policy.backups.policy == data.aws_iam_policy_document.backups.json &&
      length(data.aws_iam_policy_document.artifacts.statement) == 3 &&
      toset([for statement in data.aws_iam_policy_document.artifacts.statement : statement.sid]) == toset([
        "VersioningByProvisioningRoleOnly", "WritesByProvisioningRoleOnlyWhileFenced", "TransportSecurity",
      ]) &&
      alltrue([for statement in data.aws_iam_policy_document.artifacts.statement :
        statement.effect == "Deny" && statement.actions == toset(["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:DeleteObjectVersion"]) &&
        statement.resources == toset(["${aws_s3_bucket.artifacts.arn}/*"]) &&
        one(statement.principals).type == "*" && toset(one(statement.principals).identifiers) == toset(["*"]) &&
        one(statement.condition) == {
          test = "ArnNotEquals", variable = "aws:PrincipalArn", values = tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
        } if statement.sid == "WritesByProvisioningRoleOnlyWhileFenced"
      ]) &&
      length(data.aws_iam_policy_document.backups.statement) == 3 &&
      data.aws_iam_policy_document.backups.statement[0].sid == "WritesByBackupRolesOnly" &&
      data.aws_iam_policy_document.backups.statement[0].effect == "Deny" &&
      data.aws_iam_policy_document.backups.statement[0].actions == toset(["s3:PutObject", "s3:AbortMultipartUpload"]) &&
      data.aws_iam_policy_document.backups.statement[0].resources == toset(["${aws_s3_bucket.backups.arn}/*"]) &&
      one(data.aws_iam_policy_document.backups.statement[0].condition) == {
        test = "ArnNotEquals", variable = "aws:PrincipalArn", values = tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
      }
    )
    error_message = "The existing bucket policies stay attached and refuse artifact and backup writes by every role except provisioning during the fence."
  }
}

run "runtime_off_rejects_unfenced_artifacts" {
  command = plan

  variables {
    runtime_enabled       = false
    runtime_access_fenced = true
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["artifacts"]
    values = { policy = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["backups"]
    values = { policy = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  expect_failures = [output.runtime_enabled]
}

run "runtime_off_rejects_unfenced_backups" {
  command = plan

  variables {
    runtime_enabled       = false
    runtime_access_fenced = true
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["artifacts"]
    values = { policy = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["backups"]
    values = { policy = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  expect_failures = [output.runtime_enabled]
}

run "runtime_off_rejects_unverified_journal_policy" {
  command = plan

  variables {
    runtime_enabled       = false
    runtime_access_fenced = true
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["artifacts"]
    values = { policy = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["backups"]
    values = { policy = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.recovery_journal
    values = { json = "{\"Id\":\"journal-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["recovery_journal"]
    values = { policy = "{\"Statement\":[]}" }
  }

  expect_failures = [output.runtime_enabled]
}

run "runtime_off_retains_environment" {
  command = apply

  variables {
    runtime_enabled       = false
    runtime_access_fenced = true
    api_access            = "production"
    api_allowed_cidrs     = []
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["artifacts"]
    values = { policy = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_s3_bucket_policy.runtime_fence["backups"]
    values = { policy = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  assert {
    condition = alltrue([
      for resource in [
        aws_vpc.this, aws_internet_gateway.this, aws_route_table.public, aws_eip.nat, aws_nat_gateway.this,
        aws_route_table.private, aws_security_group.endpoints, aws_vpc_security_group_ingress_rule.endpoints,
        aws_iam_role.cluster, aws_iam_role_policy_attachment.cluster, aws_cloudwatch_log_group.cluster,
        aws_eks_cluster.this, aws_iam_openid_connect_provider.cluster, aws_eks_access_entry.provisioning,
        aws_eks_access_policy_association.provisioning, aws_iam_role.node, aws_launch_template.nodes,
        aws_eks_node_group.this, aws_route53_record.hostname, aws_iam_role.deploy_function,
        aws_cloudwatch_log_group.deploy_function, aws_iam_role_policy.deploy_function, aws_security_group.deploy_function,
        aws_vpc_security_group_egress_rule.deploy_function, aws_vpc_security_group_ingress_rule.api_from_deploy_function,
        aws_lambda_function.deploy, aws_eks_access_entry.deploy_function,
        data.aws_availability_zones.available, data.aws_iam_policy_document.s3_endpoint,
        data.aws_iam_policy_document.cluster_trust, data.aws_iam_policy_document.node_trust,
        data.aws_network_interfaces.api, data.aws_route53_zone.this, data.archive_file.deploy_function,
        data.aws_iam_policy_document.deploy_function_trust,
      ] : resource == null
    ])
    error_message = "All singleton runtime resources and their data sources are absent while the runtime is disabled."
  }

  assert {
    condition = alltrue([
      for collection in [
        aws_subnet.public, aws_subnet.private, aws_route_table_association.public, aws_route_table_association.private,
        aws_vpc_endpoint.interface, aws_eip.load_balancer, aws_iam_role_policy_attachment.node,
        aws_eks_addon.before_nodes, aws_eks_addon.after_nodes, aws_iam_role.workload, aws_iam_role_policy_attachment.workload,
        aws_iam_role_policy.workload, aws_iam_role.session_manager, aws_iam_role_policy_attachment.session_manager,
        aws_iam_instance_profile.session_manager, aws_security_group.session_manager, aws_vpc_security_group_egress_rule.session_manager,
        aws_vpc_security_group_ingress_rule.api_from_session_manager, aws_instance.session_manager,
        data.aws_network_interface.api, data.aws_network_interface.storage_endpoint, data.aws_iam_policy_document.workload_trust,
        data.aws_ssm_parameter.session_manager_ami,
      ] : length(collection) == 0
    ])
    error_message = "All runtime collections are empty, including in the configuration that would otherwise create Session Manager."
  }

  assert {
    condition = (
      !output.runtime_enabled && output.runtime_access_fenced && alltrue([
        for value in [
          output.cluster_name, output.cluster_endpoint, output.load_balancer_addresses, output.secret_reader_identity,
          output.credentials_command, output.vpc_id, output.kubernetes_service_ip, output.kubernetes_api_private_ips,
          output.storage_endpoint_ips, output.secrets_manager_endpoint_ips, output.load_balancer_subnet_ids,
          output.load_balancer_allocation_ids, output.load_balancer_controller_role_arn, output.hostname, output.server_role_arn,
          output.hosted_zone_id, output.cert_manager_role_arn, output.deployment_group, output.session_manager_instance_id,
          output.port_forward_command, output.trove_db_backup_role_arn, output.keycloak_db_backup_role_arn,
          output.artifact_backup_role_arn, output.artifact_cleanup_role_arn, output.database_operator_role_arn,
        ] : value == null
      ]) &&
      output.artifact_bucket == "trove-dev-artifacts-example" && output.backup_bucket == "trove-dev-backups-example" &&
      output.source_identity_keyring_secret == "source-identity-keyring" &&
      output.inference_provider_key_secret == "inference-provider-key" &&
      output.inference_platform_namespace == "trove-dev-inference-platform" &&
      output.region == "us-west-2" && output.account_id == "111122223333" &&
      output.secret_recovery_window_days == 0 &&
      output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 14
    )
    error_message = "Runtime outputs disappear and persistent environment outputs retain their original identities and recovery configuration."
  }

  assert {
    condition = (
      !aws_s3_bucket.artifacts.force_destroy && !aws_s3_bucket.backups.force_destroy &&
      aws_s3_bucket_public_access_block.artifacts.block_public_policy && aws_s3_bucket_public_access_block.backups.block_public_policy &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.artifacts.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.backups.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      one(aws_s3_bucket_versioning.backups.versioning_configuration).status == "Enabled" &&
      alltrue([for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : length(rule.noncurrent_version_expiration) == 0 && length(rule.expiration) == 0]) &&
      aws_s3_bucket_policy.artifacts.bucket == output.artifact_bucket && aws_s3_bucket_policy.backups.bucket == output.backup_bucket &&
      aws_s3_bucket_policy.artifacts.policy == data.aws_iam_policy_document.artifacts.json &&
      aws_s3_bucket_policy.backups.policy == data.aws_iam_policy_document.backups.json &&
      anytrue([for statement in data.aws_iam_policy_document.artifacts.statement :
        statement.sid == "WritesByProvisioningRoleOnlyWhileFenced" && statement.effect == "Deny" &&
        one(statement.condition).test == "ArnNotEquals" && one(statement.condition).variable == "aws:PrincipalArn" &&
        one(statement.condition).values == tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
      ]) &&
      one(data.aws_iam_policy_document.backups.statement[0].condition).values == tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"]) &&
      length(aws_secretsmanager_secret.deployment) == 10 &&
      alltrue([for name, secret in aws_secretsmanager_secret.deployment : secret.name == name]) &&
      aws_secretsmanager_secret.inference_provider_key.name == "inference-provider-key"
    )
    error_message = "The original bucket safeguards, provisioning-only write fences and all eleven secret containers remain managed during runtime removal."
  }

  assert {
    condition = (
      !aws_s3_bucket.recovery_journal.force_destroy &&
      one(aws_s3_bucket_versioning.recovery_journal.versioning_configuration).status == "Enabled" &&
      one(aws_s3_bucket_ownership_controls.recovery_journal.rule).object_ownership == "BucketOwnerEnforced" &&
      aws_s3_bucket_public_access_block.recovery_journal.block_public_policy &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.recovery_journal.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      aws_s3_bucket_policy.recovery_journal.bucket == output.recovery_journal_bucket &&
      jsondecode(data.aws_s3_bucket_policy.runtime_fence["recovery_journal"].policy) == jsondecode(data.aws_iam_policy_document.recovery_journal.json)
    )
    error_message = "The closed journal and its controls survive runtime teardown."
  }
}

run "runtime_recreated_while_fenced" {
  command = apply

  variables {
    runtime_access_fenced = true
  }

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-fenced-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  assert {
    condition = (
      output.runtime_enabled && output.runtime_access_fenced && output.cluster_name == "trove-dev" &&
      length(aws_subnet.private) == 2 && length(aws_iam_role.workload) == length(local.workloads) &&
      output.cluster_endpoint != null && aws_eks_access_entry.provisioning.principal_arn == "arn:aws:iam::111122223333:role/trove-dev-deployer" &&
      aws_route53_record.hostname == null && aws_eks_access_entry.deploy_function == null &&
      output.artifact_bucket == "trove-dev-artifacts-example" &&
      output.backup_bucket == "trove-dev-backups-example" &&
      output.recovery_journal_bucket == "trove-dev-journal-example" &&
      output.source_identity_keyring_secret == "source-identity-keyring" &&
      one(data.aws_iam_policy_document.backups.statement[0].condition).values == tolist(["arn:aws:iam::111122223333:role/trove-dev-deployer"])
    )
    error_message = "Runtime recreation restores the original runtime addresses and outputs while keeping public access and storage writes fenced."
  }
}

run "runtime_reopen_after_qualification" {
  command = plan

  override_data {
    target = data.aws_iam_policy_document.artifacts
    values = { json = "{\"Id\":\"artifacts-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  override_data {
    target = data.aws_iam_policy_document.backups
    values = { json = "{\"Id\":\"backups-mock\",\"Statement\":[],\"Version\":\"2012-10-17\"}" }
  }

  assert {
    condition = (
      output.runtime_enabled && !output.runtime_access_fenced &&
      aws_route53_record.hostname.name == "dev.trove.example.org" &&
      aws_eks_access_entry.deploy_function.kubernetes_groups == toset(["trove-deployment"]) &&
      length(data.aws_iam_policy_document.artifacts.statement) == 2 &&
      length(one(data.aws_iam_policy_document.backups.statement[0].condition).values) == 4 &&
      output.artifact_bucket == "trove-dev-artifacts-example" &&
      output.backup_bucket == "trove-dev-backups-example"
    )
    error_message = "Opening a qualified runtime restores the original DNS record, deployment access and backup write exceptions without changing persistent buckets."
  }
}

run "trusted_runtime_requires_a_publisher_generation" {
  command = plan
  variables {
    certificate_publisher_generation = null
  }
  expect_failures = [var.certificate_publisher_generation]
}

run "rehearsal_refuses_a_publisher_generation" {
  command = plan
  variables {
    environment            = "tlsrehearsal"
    certificate_secret_arn = null
  }
  expect_failures = [var.certificate_publisher_generation]
}
