#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The harness prepends the ordinary guardrail mocks and variables, then runs
# this test in the isolated copy with the original lifecycle rules.
run "destroy_protected_environment" {
  command = apply

  plan_options {
    target = [
      aws_s3_bucket.artifacts,
      aws_s3_bucket_public_access_block.artifacts,
      aws_s3_bucket_server_side_encryption_configuration.artifacts,
      aws_s3_bucket_policy.artifacts,
      aws_s3_bucket.backups,
      aws_s3_bucket_public_access_block.backups,
      aws_s3_bucket_server_side_encryption_configuration.backups,
      aws_s3_bucket_versioning.backups,
      aws_s3_bucket_lifecycle_configuration.backups,
      aws_s3_bucket_policy.backups,
      aws_secretsmanager_secret.deployment,
      aws_secretsmanager_secret.inference_provider_key,
    ]
  }

  assert {
    condition = (
      aws_s3_bucket.artifacts.id != aws_s3_bucket.backups.id &&
      length(aws_secretsmanager_secret.deployment) == 10 &&
      aws_secretsmanager_secret.inference_provider_key.name == "inference-provider-key"
    )
    error_message = "The negative fixture must create both buckets and all eleven secret containers."
  }
}
