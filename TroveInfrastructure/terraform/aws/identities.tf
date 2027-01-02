#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

locals {
  oidc_issuer = var.runtime_enabled ? replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "") : null

  # Roles for Kubernetes service accounts. Each role trusts exactly one
  # service account through the cluster's OIDC provider.
  workloads = merge({
    vpc-cni = {
      service_account = "kube-system:aws-node"
      managed         = ["AmazonEKS_CNI_Policy"]
    }
    ebs-csi = {
      service_account = "kube-system:ebs-csi-controller-sa"
      # This managed policy sits under the service-role path, unlike the others.
      managed = ["service-role/AmazonEBSCSIDriverPolicy"]
    }
    load-balancer-controller = {
      service_account = "kube-system:aws-load-balancer-controller"
      managed         = []
    }
    server = {
      service_account = "trove:trove-server"
      managed         = []
    }
    secret-reader = {
      service_account = "external-secrets:external-secrets-sa"
      managed         = []
    }
    cert-manager = {
      service_account = "cert-manager:cert-manager"
      managed         = []
    }
    # CloudNativePG names each cluster's service account after the cluster.
    trove-db-backup = {
      service_account = "trove:trove-db"
      managed         = []
    }
    keycloak-db-backup = {
      service_account = "trove:keycloak-db"
      managed         = []
    }
    artifact-backup = {
      service_account = "trove:trove-artifact-backup"
      managed         = []
    }
    # The side cluster of a selective repair (AWS.md), which archives nothing.
    trove-db-side-restore = {
      service_account = "trove:trove-db-side"
      managed         = []
    }
    # The CronJob that runs TroveServer cleanup-artifacts.
    artifact-cleanup = {
      service_account = "trove:trove-artifact-cleanup"
      managed         = []
    }
    # The CronJob that reports failed backups (infrastructure/aws/backup.yaml).
    backup-alert = {
      service_account = "trove:trove-backup-alert"
      managed         = []
    }
    # The provisioning step of the database operator Job.
    database-operator = {
      service_account = "trove:trove-database-operator"
      managed         = []
    }
    }, var.environment == "tlsrehearsal" ? {} : {
    certificate-publisher = {
      service_account = "trove:trove-certificate-publisher"
      managed         = []
    }
  })

  runtime_workloads = { for name, workload in local.workloads : name => workload if var.runtime_enabled }

  inference_platform_secrets = "arn:aws:secretsmanager:${var.region}:${local.account_id}:secret:${local.inference_platform_namespace}-*"

  # The key prefixes of the artifact bucket that the cleanup role lists and
  # deletes in. TroveServer names them in StoredArtifact.key,
  # StudyExportArchiveStorage.Scope.prefix and DerivedArtifactCache.root.
  artifact_cleanup_list_prefixes   = ["study-export-archives/*", "derived/*"]
  artifact_cleanup_delete_prefixes = ["artifacts/", "study-export-archives/", "derived/"]

  # The report topic of the account stack (aws/account/account-setup.yaml),
  # whose subscriber is the alert address. The boundary lets roles only
  # publish to it.
  backup_alert_topic_arn = "arn:aws:sns:${var.region}:${local.account_id}:${local.name}-spend-reports"

  # The backup bucket policy uses these names without depending on created roles.
  workload_role_names = { for name in keys(local.workloads) : name => "${local.name}-${name}" }

  # The roles that may write the backup bucket.
  backup_workloads = ["trove-db-backup", "keycloak-db-backup", "artifact-backup"]

  # Each database cluster archives under databases/SERVER/ in the backup
  # bucket, where SERVER is the cluster name, or the cluster name with a
  # suffix after a recovery (AWS.md), and has no access to the artifact
  # bucket. Barman Cloud checks the bucket with HeadBucket, which needs
  # s3:ListBucket without a prefix condition.
  database_backup_policies = {
    for cluster in ["trove-db", "keycloak-db"] : "${cluster}-backup" => jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = "s3:ListBucket"
          Resource = aws_s3_bucket.backups.arn
        },
        {
          Effect   = "Allow"
          Action   = ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"]
          Resource = "${aws_s3_bucket.backups.arn}/databases/${cluster}*"
        },
      ]
    })
  }

  # Reads the archives of the Trove database. Barman first calls HeadBucket,
  # which IAM authorizes as s3:ListBucket without a prefix. IAM cannot tell it
  # from a listing without a prefix, so the role can also list the names of
  # every object in the bucket. A listing that names another prefix is denied.
  side_restore_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.backups.arn
        Condition = { StringLikeIfExists = { "s3:prefix" = ["databases/trove-db*"] } }
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.backups.arn}/databases/trove-db*"
      },
    ]
  })

  # Inline policies by workload. Values may be unknown until apply; the keys are static.
  workload_policies = var.runtime_enabled ? merge(local.database_backup_policies, {
    load-balancer-controller = local.load_balancer_controller_policy
    trove-db-side-restore    = local.side_restore_policy

    # Exactly the bucket permissions from AWS.md. Changing versioning is not
    # granted here and is denied by the bucket policy.
    server = jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = ["s3:ListBucket", "s3:GetBucketVersioning"]
          Resource = aws_s3_bucket.artifacts.arn
        },
        {
          Effect   = "Allow"
          Action   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
          Resource = "${aws_s3_bucket.artifacts.arn}/*"
        },
        # The platform inference credentials that administrators register
        # and rotate, and that inference requests read.
        {
          Effect   = "Allow"
          Action   = ["secretsmanager:CreateSecret", "secretsmanager:PutSecretValue", "secretsmanager:GetSecretValue"]
          Resource = local.inference_platform_secrets
        },
      ]
    })

    # Reads the inference provider's key, creates the platform credential that
    # holds it, sealed, and reads platform credentials: the previous route
    # generation's key, which a new generation carries over, and a first write
    # whose response was lost. It cannot change existing credentials.
    database-operator = jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = "secretsmanager:GetSecretValue"
          Resource = aws_secretsmanager_secret.inference_provider_key.arn
        },
        {
          Effect   = "Allow"
          Action   = ["secretsmanager:CreateSecret", "secretsmanager:GetSecretValue"]
          Resource = local.inference_platform_secrets
        },
      ]
    })

    # Reads the artifact bucket, writes copies under artifacts/ and keyring
    # version records under keyring-versions/ in the backup bucket, and reads
    # the keyring secret's metadata, not its value. It cannot change or delete
    # artifacts; an overwritten copy stays as a noncurrent version.
    artifact-backup = jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = "s3:ListBucket"
          Resource = [aws_s3_bucket.artifacts.arn, aws_s3_bucket.backups.arn]
        },
        {
          Effect   = "Allow"
          Action   = "s3:GetObject"
          Resource = "${aws_s3_bucket.artifacts.arn}/*"
        },
        {
          Effect   = "Allow"
          Action   = ["s3:PutObject", "s3:AbortMultipartUpload"]
          Resource = ["${aws_s3_bucket.backups.arn}/artifacts/*", "${aws_s3_bucket.backups.arn}/keyring-versions/*"]
        },
        {
          Effect   = "Allow"
          Action   = "secretsmanager:DescribeSecret"
          Resource = aws_secretsmanager_secret.deployment["source-identity-keyring"].arn
        },
      ]
    })

    # Sends the message of a failed backup check to the report topic.
    backup-alert = jsonencode({
      Version = "2012-10-17"
      Statement = [{
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = local.backup_alert_topic_arn
      }]
    })

    # Lists and deletes the objects that cleanup-artifacts removes: stored
    # artifacts under artifacts/, which it deletes by key, the objects of
    # abandoned export attempts under study-export-archives/ and derived
    # artifacts under derived/, which it lists by prefix. It checks versioning
    # before each deletion. It cannot read or write objects.
    artifact-cleanup = jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = "s3:GetBucketVersioning"
          Resource = aws_s3_bucket.artifacts.arn
        },
        {
          Effect    = "Allow"
          Action    = "s3:ListBucket"
          Resource  = aws_s3_bucket.artifacts.arn
          Condition = { StringLike = { "s3:prefix" = local.artifact_cleanup_list_prefixes } }
        },
        {
          Effect   = "Allow"
          Action   = "s3:DeleteObject"
          Resource = [for prefix in local.artifact_cleanup_delete_prefixes : "${aws_s3_bucket.artifacts.arn}/${prefix}*"]
        },
      ]
    })

    # External Secrets reads only the deployment's application credentials.
    secret-reader = jsonencode({
      Version = "2012-10-17"
      Statement = [{
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = sort([for secret in aws_secretsmanager_secret.deployment : secret.arn])
      }]
    })

    # The DNS-01 validation record of the deployment hostname in the one
    # hosted zone. The issuer names the zone, so no zone lookup is granted.
    cert-manager = jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Effect   = "Allow"
          Action   = "route53:GetChange"
          Resource = "arn:aws:route53:::change/*"
        },
        {
          Effect   = "Allow"
          Action   = "route53:ListResourceRecordSets"
          Resource = data.aws_route53_zone.this.arn
        },
        {
          Effect   = "Allow"
          Action   = "route53:ChangeResourceRecordSets"
          Resource = data.aws_route53_zone.this.arn
          Condition = {
            "ForAllValues:StringEquals" = {
              "route53:ChangeResourceRecordSetsRecordTypes"           = ["TXT"]
              "route53:ChangeResourceRecordSetsNormalizedRecordNames" = ["_acme-challenge.${local.hostname}"]
            }
          }
        },
      ]
    })
    }, var.environment == "tlsrehearsal" ? {} : {
    certificate-publisher = jsonencode({
      Version = "2012-10-17"
      Statement = [{
        Effect = "Allow"
        Action = [
          "secretsmanager:DescribeSecret", "secretsmanager:ListSecretVersionIds",
          "secretsmanager:GetSecretValue", "secretsmanager:PutSecretValue",
          "secretsmanager:UpdateSecretVersionStage",
        ]
        Resource = data.aws_secretsmanager_secret.certificate[0].arn
        Condition = {
          StringEquals = {
            "aws:ResourceTag/Environment"      = var.environment
            "aws:ResourceTag/Hostname"         = local.hostname
            "aws:ResourceTag/managed-by"       = "external-secrets"
            "aws:ResourceTag/ActiveGeneration" = var.certificate_publisher_generation
          }
          StringLike = {
            "aws:ResourceTag/BootstrapIntent" = [
              "registered:${var.certificate_publisher_generation}:*:empty",
              "registered:${var.certificate_publisher_generation}:*:ready",
            ]
          }
        }
      }]
    })
  }) : {}

  # The AWS Load Balancer Controller policy without the Cognito, ACM, WAF and
  # Shield statements, which the account boundary denies; the controller needs
  # those integrations disabled.
  elb_cluster_tag = "aws:ResourceTag/elbv2.k8s.aws/cluster"
  elb_request_tag = "aws:RequestTag/elbv2.k8s.aws/cluster"
  elb_arn         = "arn:aws:elasticloadbalancing:*:*"
  load_balancer_controller_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "iam:CreateServiceLinkedRole"
        Resource  = "*"
        Condition = { StringEquals = { "iam:AWSServiceName" = "elasticloadbalancing.amazonaws.com" } }
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:DescribeAccountAttributes", "ec2:DescribeAddresses", "ec2:DescribeAvailabilityZones",
          "ec2:DescribeInternetGateways", "ec2:DescribeVpcs", "ec2:DescribeVpcPeeringConnections",
          "ec2:DescribeSubnets", "ec2:DescribeSecurityGroups", "ec2:DescribeInstances",
          "ec2:DescribeNetworkInterfaces", "ec2:DescribeTags", "ec2:GetCoipPoolUsage", "ec2:DescribeCoipPools",
          "ec2:GetSecurityGroupsForVpc", "ec2:ValidateSecurityGroupQuotasForInterface", "ec2:DescribeIpamPools",
          "ec2:DescribeRouteTables", "elasticloadbalancing:Describe*",
        ]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress", "ec2:CreateSecurityGroup"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = "arn:aws:ec2:*:*:security-group/*"
        Condition = {
          StringEquals = { "ec2:CreateAction" = "CreateSecurityGroup" }
          Null         = { (local.elb_request_tag) = "false" }
        }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:CreateTags", "ec2:DeleteTags"]
        Resource  = "arn:aws:ec2:*:*:security-group/*"
        Condition = { Null = { (local.elb_request_tag) = "true", (local.elb_cluster_tag) = "false" } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress", "ec2:DeleteSecurityGroup"]
        Resource  = "*"
        Condition = { Null = { (local.elb_cluster_tag) = "false" } }
      },
      {
        Effect    = "Allow"
        Action    = ["elasticloadbalancing:CreateLoadBalancer", "elasticloadbalancing:CreateTargetGroup"]
        Resource  = "*"
        Condition = { Null = { (local.elb_request_tag) = "false" } }
      },
      {
        Effect = "Allow"
        Action = [
          "elasticloadbalancing:CreateListener", "elasticloadbalancing:DeleteListener",
          "elasticloadbalancing:CreateRule", "elasticloadbalancing:DeleteRule",
          "elasticloadbalancing:ModifyListener", "elasticloadbalancing:AddListenerCertificates",
          "elasticloadbalancing:RemoveListenerCertificates", "elasticloadbalancing:ModifyRule",
          "elasticloadbalancing:SetRulePriorities",
        ]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"]
        Resource  = ["${local.elb_arn}:targetgroup/*/*", "${local.elb_arn}:loadbalancer/net/*/*", "${local.elb_arn}:loadbalancer/app/*/*"]
        Condition = { Null = { (local.elb_request_tag) = "true", (local.elb_cluster_tag) = "false" } }
      },
      {
        Effect = "Allow"
        Action = ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"]
        Resource = [
          "${local.elb_arn}:listener/net/*/*/*", "${local.elb_arn}:listener/app/*/*/*",
          "${local.elb_arn}:listener-rule/net/*/*/*", "${local.elb_arn}:listener-rule/app/*/*/*",
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "elasticloadbalancing:ModifyLoadBalancerAttributes", "elasticloadbalancing:SetIpAddressType",
          "elasticloadbalancing:SetSecurityGroups", "elasticloadbalancing:SetSubnets",
          "elasticloadbalancing:DeleteLoadBalancer", "elasticloadbalancing:ModifyTargetGroup",
          "elasticloadbalancing:ModifyTargetGroupAttributes", "elasticloadbalancing:DeleteTargetGroup",
          "elasticloadbalancing:ModifyListenerAttributes", "elasticloadbalancing:ModifyCapacityReservation",
          "elasticloadbalancing:ModifyIpPools",
        ]
        Resource  = "*"
        Condition = { Null = { (local.elb_cluster_tag) = "false" } }
      },
      {
        Effect   = "Allow"
        Action   = "elasticloadbalancing:AddTags"
        Resource = ["${local.elb_arn}:targetgroup/*/*", "${local.elb_arn}:loadbalancer/net/*/*", "${local.elb_arn}:loadbalancer/app/*/*"]
        Condition = {
          StringEquals = { "elasticloadbalancing:CreateAction" = ["CreateTargetGroup", "CreateLoadBalancer"] }
          Null         = { (local.elb_request_tag) = "false" }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:RegisterTargets", "elasticloadbalancing:DeregisterTargets"]
        Resource = "${local.elb_arn}:targetgroup/*/*"
      },
    ]
  })
}

data "aws_iam_policy_document" "workload_trust" {
  for_each = local.runtime_workloads

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.cluster.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:${each.value.service_account}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "workload" {
  for_each = local.runtime_workloads

  # Only the certificate identity changes across generations. The name binds
  # the allocated generation to the cluster's independent OIDC issuer.
  name = each.key == "certificate-publisher" ? (
    "${local.name}-certpub-${substr(sha256("${var.certificate_publisher_generation}:${local.oidc_issuer}"), 0, 32)}"
  ) : local.workload_role_names[each.key]
  path                 = "/"
  assume_role_policy   = data.aws_iam_policy_document.workload_trust[each.key].json
  permissions_boundary = local.permissions_boundary
}

resource "aws_iam_role_policy_attachment" "workload" {
  for_each = merge([
    for workload, settings in local.runtime_workloads : {
      for policy in settings.managed : "${workload}/${policy}" => { role = workload, policy = policy }
    }
  ]...)

  role       = aws_iam_role.workload[each.value.role].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value.policy}"
}

resource "aws_iam_role_policy" "workload" {
  for_each = local.workload_policies

  name   = each.key
  role   = aws_iam_role.workload[each.key].id
  policy = each.value
}
