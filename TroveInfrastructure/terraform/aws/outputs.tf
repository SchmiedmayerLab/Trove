#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Shared outputs, see ../README.md.

output "cluster_name" {
  description = "EKS cluster name."
  value       = var.runtime_enabled ? aws_eks_cluster.this.name : null
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint."
  value       = var.runtime_enabled ? aws_eks_cluster.this.endpoint : null
}

output "load_balancer_addresses" {
  description = "Elastic IP addresses of the load balancer, in public subnet order."
  value       = var.runtime_enabled ? aws_eip.load_balancer[*].public_ip : null
}

output "secret_reader_identity" {
  description = "Role that External Secrets assumes to read the deployment secrets."
  value       = var.runtime_enabled ? aws_iam_role.workload["secret-reader"].arn : null
}

output "credentials_command" {
  description = "Writes the cluster credentials to the local kubeconfig."
  value       = var.runtime_enabled ? "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --alias ${aws_eks_cluster.this.name}" : null
}

# AWS outputs for the site values in ../../AWS.md.

output "region" {
  description = "Region of the cluster, bucket and secrets."
  value       = var.region
}

output "tags" {
  description = "Tags of every resource, for the resources that controllers in the cluster create."
  value       = local.tags
}

output "vpc_id" {
  description = "VPC of the cluster, for the AWS Load Balancer Controller."
  value       = var.runtime_enabled ? aws_vpc.this.id : null
}

output "kubernetes_service_ip" {
  description = "Address of the kubernetes.default Service."
  value       = var.runtime_enabled ? cidrhost(local.service_cidr, 1) : null
}

output "kubernetes_api_private_ips" {
  description = "Private addresses of the EKS API in the cluster subnets. Empty until the first plan after the cluster exists."
  value       = var.runtime_enabled ? sort([for interface in data.aws_network_interface.api : interface.private_ip]) : null
}

output "storage_endpoint_ips" {
  description = "Private addresses of the S3 and STS interface endpoints."
  value       = var.runtime_enabled ? sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if !startswith(key, "secretsmanager-")]) : null
}

output "sts_endpoint_ips" {
  description = "Private addresses of the regional STS interface endpoint."
  value       = sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if startswith(key, "sts-")])
}

output "secrets_manager_endpoint_ips" {
  description = "Private addresses of the Secrets Manager interface endpoint."
  value       = var.runtime_enabled ? sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if startswith(key, "secretsmanager-")]) : null
}

output "source_identity_keyring_secret" {
  description = "Name of the secret with the source identity keyring, whose version the artifact copy records."
  value       = aws_secretsmanager_secret.deployment["source-identity-keyring"].name
}

output "load_balancer_subnet_ids" {
  description = "Public subnet IDs for the load balancer, in the order of the allocation IDs."
  value       = var.runtime_enabled ? aws_subnet.public[*].id : null
}

output "load_balancer_allocation_ids" {
  description = "Elastic IP allocation IDs for the load balancer, in public subnet order."
  value       = var.runtime_enabled ? aws_eip.load_balancer[*].allocation_id : null
}

output "load_balancer_controller_role_arn" {
  description = "Role of the AWS Load Balancer Controller service account."
  value       = var.runtime_enabled ? aws_iam_role.workload["load-balancer-controller"].arn : null
}

output "tls_rehearsal" {
  description = "The disposable TLS rehearsal has no trusted certificate publisher or store access."
  value       = var.environment == "tlsrehearsal"
  depends_on  = [aws_iam_role_policy.workload]
}

output "hostname" {
  description = "Runtime hostname; its public A record is withheld while access is fenced."
  value       = var.runtime_enabled ? local.hostname : null
}

output "server_role_arn" {
  description = "Role of the trove-server service account."
  value       = var.runtime_enabled ? aws_iam_role.workload["server"].arn : null
}

output "hosted_zone_id" {
  description = "Hosted zone of the hostname, for the cert-manager DNS-01 issuer."
  value       = var.runtime_enabled ? data.aws_route53_zone.this.zone_id : null
}

output "cert_manager_role_arn" {
  description = "Role of the cert-manager service account for DNS-01 validation."
  value       = var.runtime_enabled ? aws_iam_role.workload["cert-manager"].arn : null
}

output "artifact_bucket" {
  description = "Name of the artifact bucket."
  value       = aws_s3_bucket.artifacts.id
}

output "deployment_group" {
  description = "Kubernetes group of the deployment function, which may get and patch the root Application when access is open."
  value       = var.runtime_enabled ? (var.runtime_access_fenced ? local.deployment_group : one(aws_eks_access_entry.deploy_function.kubernetes_groups)) : null
}

output "session_manager_instance_id" {
  description = "Instance for the Kubernetes API port forward in the production setting, otherwise null."
  value       = one(aws_instance.session_manager[*].id)
}

output "port_forward_command" {
  description = "Forwards local port 8443 to the private Kubernetes API in the production setting, otherwise null."
  value = local.session_manager == 1 ? join(" ", [
    "aws ssm start-session --region ${var.region}",
    "--target ${aws_instance.session_manager[0].id}",
    "--document-name AWS-StartPortForwardingSessionToRemoteHost",
    "--parameters host=${trimprefix(aws_eks_cluster.this.endpoint, "https://")},portNumber=443,localPortNumber=8443",
  ]) : null
}

output "recovery_policy" {
  description = "Application recovery policy used by the AWS cluster configuration."
  value       = var.recovery_policy
}

output "archive_generation" {
  description = "Persistent approved database archive generation, independent of the runtime lifetime."
  value       = var.archive_generation
}

output "backup_bucket" {
  description = "Name of the backup bucket for the database archives and the artifact copies."
  value       = aws_s3_bucket.backups.id
}

output "trove_db_backup_role_arn" {
  description = "Role of the trove-db cluster's service account for its backups."
  value       = var.runtime_enabled ? aws_iam_role.workload["trove-db-backup"].arn : null
}

output "keycloak_db_backup_role_arn" {
  description = "Role of the keycloak-db cluster's service account for its backups."
  value       = var.runtime_enabled ? aws_iam_role.workload["keycloak-db-backup"].arn : null
}

output "artifact_backup_role_arn" {
  description = "Role of the trove-artifact-backup service account that copies the artifacts."
  value       = var.runtime_enabled ? aws_iam_role.workload["artifact-backup"].arn : null
}

output "artifact_cleanup_role_arn" {
  description = "Role of the trove-artifact-cleanup service account that deletes expired artifacts."
  value       = var.runtime_enabled ? aws_iam_role.workload["artifact-cleanup"].arn : null
}

output "account_id" {
  description = "AWS account of the deployment."
  value       = local.account_id
}

output "database_operator_role_arn" {
  description = "Role of the database operator Job's service account, which imports the inference provider's key."
  value       = var.runtime_enabled ? aws_iam_role.workload["database-operator"].arn : null
}

output "inference_provider_key_secret" {
  description = "Secret that holds the inference provider's key."
  value       = aws_secretsmanager_secret.inference_provider_key.name
}

output "inference_platform_namespace" {
  description = "Name prefix of the secrets that hold the platform inference credentials."
  value       = local.inference_platform_namespace
}

output "secret_recovery_window_days" {
  description = "Recovery window of deleted secrets in days; 0 deletes them at once. The removal of platform credentials uses it."
  value       = local.secret_recovery_window_days
}

output "certificate_secret_arn" {
  description = "Exact independently provisioned certificate store ARN, absent in tlsrehearsal."
  value       = one(data.aws_secretsmanager_secret.certificate[*].arn)
}

output "certificate_publisher_role_arn" {
  description = "Generation-specific role of the trusted certificate publisher service account, absent in tlsrehearsal and while the runtime is off."
  value       = try(aws_iam_role.workload["certificate-publisher"].arn, null)
  depends_on  = [aws_iam_role_policy.workload]
}

output "recovery_journal_bucket" {
  description = "Persistent bucket for independent restriction history."
  value       = aws_s3_bucket.recovery_journal.id
}

output "certificate_publisher_role_id" {
  description = "Immutable IAM role ID used by the retained store policy. A recreated role has a different ID."
  value       = try(aws_iam_role.workload["certificate-publisher"].unique_id, null)
}

output "certificate_publisher_generation" {
  description = "Independently allocated generation bound to the publisher role."
  value       = var.certificate_publisher_generation
}

output "runtime_enabled" {
  description = "Whether the replaceable runtime is provisioned."
  value       = var.runtime_enabled

  precondition {
    condition = var.runtime_enabled ? true : try(
      var.runtime_access_fenced &&
      jsondecode(data.aws_s3_bucket_policy.runtime_fence["artifacts"].policy) == jsondecode(data.aws_iam_policy_document.artifacts.json) &&
      jsondecode(data.aws_s3_bucket_policy.runtime_fence["backups"].policy) == jsondecode(data.aws_iam_policy_document.backups.json) &&
      jsondecode(data.aws_s3_bucket_policy.runtime_fence["recovery_journal"].policy) == jsondecode(data.aws_iam_policy_document.recovery_journal.json),
      false
    )
    error_message = "Before disabling the runtime, apply and verify the artifact, backup and recovery journal bucket fences with the runtime still enabled."
  }

  precondition {
    condition = var.runtime_enabled || var.environment == "tlsrehearsal" ? true : try(
      jsondecode(data.aws_secretsmanager_secret.certificate[0].policy) == jsondecode(jsonencode({
        Version = "2012-10-17"
        Statement = [{
          Sid       = "FenceCertificateStore"
          Effect    = "Deny"
          Principal = "*"
          Action    = "secretsmanager:*"
          Resource  = var.certificate_secret_arn
          Condition = { ArnNotEquals = { "aws:PrincipalArn" = local.provisioning_role_arn } }
        }]
      })), false
    )
    error_message = "Before disabling the runtime, verify the retained certificate store has its provisioning-only fence."
  }
}

output "runtime_access_fenced" {
  description = "Whether runtime DNS and automated deployment access are withheld, artifact and backup writes restricted to provisioning, and journal workload access closed."
  value       = var.runtime_access_fenced
}
