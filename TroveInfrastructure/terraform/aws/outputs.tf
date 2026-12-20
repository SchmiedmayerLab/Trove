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
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint."
  value       = aws_eks_cluster.this.endpoint
}

output "load_balancer_addresses" {
  description = "Elastic IP addresses of the load balancer, in public subnet order."
  value       = aws_eip.load_balancer[*].public_ip
}

output "secret_reader_identity" {
  description = "Role that External Secrets assumes to read the deployment secrets."
  value       = aws_iam_role.workload["secret-reader"].arn
}

output "credentials_command" {
  description = "Writes the cluster credentials to the local kubeconfig."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --alias ${aws_eks_cluster.this.name}"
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
  value       = aws_vpc.this.id
}

output "kubernetes_service_ip" {
  description = "Address of the kubernetes.default Service."
  value       = cidrhost(local.service_cidr, 1)
}

output "kubernetes_api_private_ips" {
  description = "Private addresses of the EKS API in the cluster subnets. Empty until the first plan after the cluster exists."
  value       = sort([for interface in data.aws_network_interface.api : interface.private_ip])
}

output "storage_endpoint_ips" {
  description = "Private addresses of the S3 and STS interface endpoints."
  value       = sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if !startswith(key, "secretsmanager-")])
}

output "sts_endpoint_ips" {
  description = "Private addresses of the regional STS interface endpoint."
  value       = sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if startswith(key, "sts-")])
}

output "secrets_manager_endpoint_ips" {
  description = "Private addresses of the Secrets Manager interface endpoint."
  value       = sort([for key, interface in data.aws_network_interface.storage_endpoint : interface.private_ip if startswith(key, "secretsmanager-")])
}

output "source_identity_keyring_secret" {
  description = "Name of the secret with the source identity keyring, whose version the artifact copy records."
  value       = aws_secretsmanager_secret.deployment["source-identity-keyring"].name
}

output "load_balancer_subnet_ids" {
  description = "Public subnet IDs for the load balancer, in the order of the allocation IDs."
  value       = aws_subnet.public[*].id
}

output "load_balancer_allocation_ids" {
  description = "Elastic IP allocation IDs for the load balancer, in public subnet order."
  value       = aws_eip.load_balancer[*].allocation_id
}

output "load_balancer_controller_role_arn" {
  description = "Role of the AWS Load Balancer Controller service account."
  value       = aws_iam_role.workload["load-balancer-controller"].arn
}

output "tls_rehearsal" {
  description = "The disposable TLS rehearsal has no trusted certificate publisher or store access."
  value       = var.environment == "tlsrehearsal"
  depends_on  = [aws_iam_role_policy.workload]
}

output "hostname" {
  description = "Deployment hostname with its A record on the load balancer addresses."
  value       = local.hostname
}

output "server_role_arn" {
  description = "Role of the trove-server service account."
  value       = aws_iam_role.workload["server"].arn
}

output "hosted_zone_id" {
  description = "Hosted zone of the hostname, for the cert-manager DNS-01 issuer."
  value       = data.aws_route53_zone.this.zone_id
}

output "cert_manager_role_arn" {
  description = "Role of the cert-manager service account for DNS-01 validation."
  value       = aws_iam_role.workload["cert-manager"].arn
}

output "artifact_bucket" {
  description = "Name of the artifact bucket."
  value       = aws_s3_bucket.artifacts.id
}

output "deployment_group" {
  description = "Kubernetes group of the deployment function, which may get and patch the root Application."
  value       = one(aws_eks_access_entry.deploy_function.kubernetes_groups)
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

output "backup_bucket" {
  description = "Name of the backup bucket for the database archives and the artifact copies."
  value       = aws_s3_bucket.backups.id
}

output "trove_db_backup_role_arn" {
  description = "Role of the trove-db cluster's service account for its backups."
  value       = aws_iam_role.workload["trove-db-backup"].arn
}

output "keycloak_db_backup_role_arn" {
  description = "Role of the keycloak-db cluster's service account for its backups."
  value       = aws_iam_role.workload["keycloak-db-backup"].arn
}

output "artifact_backup_role_arn" {
  description = "Role of the trove-artifact-backup service account that copies the artifacts."
  value       = aws_iam_role.workload["artifact-backup"].arn
}

output "artifact_cleanup_role_arn" {
  description = "Role of the trove-artifact-cleanup service account that deletes expired artifacts."
  value       = aws_iam_role.workload["artifact-cleanup"].arn
}

output "account_id" {
  description = "AWS account of the deployment."
  value       = local.account_id
}

output "database_operator_role_arn" {
  description = "Role of the database operator Job's service account, which imports the inference provider's key."
  value       = aws_iam_role.workload["database-operator"].arn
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
  description = "Role of the trusted certificate publisher service account, absent in tlsrehearsal."
  value       = try(aws_iam_role.workload["certificate-publisher"].arn, null)
  depends_on  = [aws_iam_role_policy.workload]
}
