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
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-west-2c", "us-west-2a", "us-west-2b"] }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_data "aws_lambda_function" {
    defaults = { reserved_concurrent_executions = -1 }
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

override_resource {
  target = aws_secretsmanager_secret.inference_provider_key
  values = { arn = "arn:aws:secretsmanager:us-west-2:111122223333:secret:inference-provider-key-AbCdEf" }
}

override_resource {
  target = aws_s3_bucket.backups
  values = { id = "trove-dev-backups-example", arn = "arn:aws:s3:::trove-dev-backups-example" }
}

variables {
  dns_zone_name     = "trove.example.org"
  api_allowed_cidrs = ["198.51.100.0/24"]
}

# Plan other environments before the dev fixture creates synthetic state.

run "other_environment" {
  command = plan
  variables {
    environment   = "test"
    dns_zone_name = "Trove.Example.org."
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

  assert {
    condition     = output.recovery_policy.mode == "bounded" && output.recovery_policy.window_days == 14
    error_message = "Production requires bounded recovery."
  }
}

run "disposable_staging_is_invalid" {
  command = plan
  variables {
    environment     = "staging"
    recovery_policy = { mode = "disposable" }
  }
  expect_failures = [var.recovery_policy]
}

run "disposable_production_is_invalid" {
  command = plan
  variables {
    environment     = "prod"
    recovery_policy = { mode = "disposable" }
  }
  expect_failures = [var.recovery_policy]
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

run "plan_shows_a_blocked_deploy_function" {
  command = plan

  override_data {
    target = data.aws_lambda_function.deploy
    values = { reserved_concurrent_executions = 0 }
  }

  expect_failures = [check.deploy_function_not_blocked]
}

run "development" {
  command = apply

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
      {
        Effect = "Allow",
        Action = [
          "secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret", "secretsmanager:PutSecretValue",
          "secretsmanager:DeleteResourcePolicy",
        ],
        Resource = "arn:aws:secretsmanager:us-west-2:111122223333:secret:tls-certificate-??????",
      },
    ]
    error_message = "The secret reader may only read the deployment secrets, and read and save the platform certificate."
  }

  assert {
    condition = (
      !contains(keys(aws_secretsmanager_secret.deployment), "tls-certificate") &&
      alltrue([for name, policy in aws_iam_role_policy.workload : name == "secret-reader" || !strcontains(policy.policy, "tls-certificate")])
    )
    error_message = "OpenTofu does not manage the certificate secret, so a destroy keeps it, and only the secret reader may use it."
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
          Effect   = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:AbortMultipartUpload"],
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
      !aws_s3_bucket.backups.object_lock_enabled &&
      !aws_s3_bucket.backups.force_destroy &&
      startswith(aws_s3_bucket.backups.bucket_prefix, "trove-dev-backups-") &&
      aws_s3_bucket_public_access_block.backups.block_public_acls &&
      aws_s3_bucket_public_access_block.backups.block_public_policy &&
      aws_s3_bucket_public_access_block.backups.ignore_public_acls &&
      aws_s3_bucket_public_access_block.backups.restrict_public_buckets &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.backups.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256" &&
      one(aws_s3_bucket_versioning.backups.versioning_configuration).status == "Enabled" &&
      toset([for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : rule.id]) == toset(["expire-noncurrent-versions", "remove-expired-delete-markers"]) &&
      alltrue([for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : rule.status == "Enabled"]) &&
      [for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : one(rule.noncurrent_version_expiration).noncurrent_days if length(rule.noncurrent_version_expiration) > 0] == [7] &&
      [for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : one(rule.noncurrent_version_expiration).noncurrent_days if rule.id == "expire-noncurrent-versions"] == [7] &&
      [for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : one(rule.abort_incomplete_multipart_upload).days_after_initiation if rule.id == "expire-noncurrent-versions"] == [7] &&
      [for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : one(rule.expiration).expired_object_delete_marker if rule.id == "remove-expired-delete-markers"] == [true]
    )
    error_message = "The backup bucket blocks public access, uses SSE-S3, keeps noncurrent versions and incomplete uploads for seven days, and removes expired delete markers."
  }

  assert {
    condition = (
      aws_s3_bucket_policy.backups.bucket == aws_s3_bucket.backups.id &&
      aws_s3_bucket_policy.backups.policy == data.aws_iam_policy_document.backups.json &&
      length(data.aws_iam_policy_document.backups.statement) == 3 &&
      data.aws_iam_policy_document.backups.statement[0].sid == "WritesByBackupRolesOnly" &&
      data.aws_iam_policy_document.backups.statement[0].effect == "Deny" &&
      data.aws_iam_policy_document.backups.statement[0].actions == toset(["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]) &&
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
      data.aws_iam_policy_document.backups.statement[1].actions == toset(["s3:DeleteObjectVersion"]) &&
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

run "production" {
  command = plan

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

  variables {
    recovery_policy = { mode = "disposable" }
  }

  assert {
    condition = (
      output.recovery_policy.mode == "disposable" && output.recovery_policy.window_days == null &&
      !aws_s3_bucket.backups.force_destroy &&
      one(aws_s3_bucket_versioning.backups.versioning_configuration).status == "Enabled" &&
      [for rule in aws_s3_bucket_lifecycle_configuration.backups.rule : one(rule.noncurrent_version_expiration).noncurrent_days if length(rule.noncurrent_version_expiration) > 0] == [7] &&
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
