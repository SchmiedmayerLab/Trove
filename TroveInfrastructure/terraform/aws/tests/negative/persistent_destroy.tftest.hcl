#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# The harness prepends the ordinary guardrail mocks and variables. Rehearse
# runtime removal with the original persistence guards throughout. Both applies
# use the full graph: a targeted apply can crash OpenTofu 1.13.9 when the
# runtime_enabled output precondition depends on disabled policy readbacks.
run "create_fenced_runtime" {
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
      output.runtime_enabled && output.runtime_access_fenced && aws_eks_cluster.this != null &&
      aws_s3_bucket.artifacts.id != aws_s3_bucket.backups.id &&
      aws_s3_bucket.recovery_journal.id == "trove-dev-journal-example" &&
      length(aws_secretsmanager_secret.deployment) == 10 &&
      aws_secretsmanager_secret.inference_provider_key.name == "inference-provider-key"
    )
    error_message = "The fixture must create a fenced runtime, all three buckets and all eleven secret containers."
  }
}

run "destroy_protected_environment" {
  command = apply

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

  assert {
    condition = (
      !output.runtime_enabled && output.runtime_access_fenced &&
      aws_eks_cluster.this == null && aws_vpc.this == null && aws_lambda_function.deploy == null &&
      length(aws_iam_role.workload) == 0 &&
      aws_s3_bucket.artifacts.id != aws_s3_bucket.backups.id &&
      aws_s3_bucket.recovery_journal.id == "trove-dev-journal-example" &&
      length(aws_secretsmanager_secret.deployment) == 10 &&
      aws_secretsmanager_secret.inference_provider_key.name == "inference-provider-key"
    )
    error_message = "Runtime removal must leave the original protected buckets and eleven secret containers for destroy refusal."
  }
}
