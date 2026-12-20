#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Artifact bucket. It stays unversioned from creation: the server refuses to
# start with enabled or suspended versioning. Keep the bucket and its
# safeguards across runtime changes; emptying it requires separate retirement.
resource "aws_s3_bucket" "artifacts" {
  bucket_prefix       = "${local.name}-artifacts-"
  object_lock_enabled = false
  force_destroy       = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Only the provisioning role may change versioning, and every request uses TLS.
data "aws_iam_policy_document" "artifacts" {
  statement {
    sid       = "VersioningByProvisioningRoleOnly"
    effect    = "Deny"
    actions   = ["s3:PutBucketVersioning"]
    resources = [aws_s3_bucket.artifacts.arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = [local.provisioning_role_arn]
    }
  }

  # Keep stale workload sessions from changing retained artifacts during a rebuild.
  dynamic "statement" {
    for_each = var.runtime_access_fenced ? [true] : []
    content {
      sid       = "WritesByProvisioningRoleOnlyWhileFenced"
      effect    = "Deny"
      actions   = ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:DeleteObjectVersion"]
      resources = ["${aws_s3_bucket.artifacts.arn}/*"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnNotEquals"
        variable = "aws:PrincipalArn"
        values   = [local.provisioning_role_arn]
      }
    }
  }

  statement {
    sid       = "TransportSecurity"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = data.aws_iam_policy_document.artifacts.json

  depends_on = [aws_s3_bucket_public_access_block.artifacts]

  lifecycle {
    prevent_destroy = true
  }
}

# Backup bucket for the database base backups and WAL archives, the copies of
# the artifacts and the keyring version records. It is separate from the
# artifact bucket: the server role has no access to it, and only the backup
# roles and the provisioning role may write or delete objects in it.
resource "aws_s3_bucket" "backups" {
  bucket_prefix       = "${local.name}-backups-"
  object_lock_enabled = false
  force_destroy       = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket = aws_s3_bucket.backups.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Versioned, unlike the artifact bucket, whose versioning the server refuses:
# an object that a backup role overwrites or deletes stays recoverable as a
# noncurrent version for seven days. The roles cannot delete versions.
resource "aws_s3_bucket_versioning" "backups" {
  bucket = aws_s3_bucket.backups.id

  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 7
    }

    # Parts of an interrupted multipart upload are billed until they are removed.
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  rule {
    id     = "remove-expired-delete-markers"
    status = "Enabled"

    filter {}

    expiration {
      expired_object_delete_marker = true
    }
  }

  depends_on = [aws_s3_bucket_versioning.backups]

  lifecycle {
    prevent_destroy = true
  }
}

data "aws_iam_policy_document" "backups" {
  statement {
    sid       = "WritesByBackupRolesOnly"
    effect    = "Deny"
    actions   = ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
    resources = ["${aws_s3_bucket.backups.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = var.runtime_access_fenced ? [local.provisioning_role_arn] : concat([local.provisioning_role_arn], [for name in local.backup_workloads : "arn:aws:iam::${local.account_id}:role/${local.workload_role_names[name]}"])
    }
  }

  # Barman retention deletes current objects, which leaves noncurrent
  # versions; the lifecycle rule, which bucket policies do not govern, expires
  # them. Only the provisioning role deletes versions, to empty the bucket.
  statement {
    sid       = "VersionDeletionByProvisioningRoleOnly"
    effect    = "Deny"
    actions   = ["s3:DeleteObjectVersion"]
    resources = ["${aws_s3_bucket.backups.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = [local.provisioning_role_arn]
    }
  }

  statement {
    sid       = "TransportSecurity"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "backups" {
  bucket = aws_s3_bucket.backups.id
  policy = data.aws_iam_policy_document.backups.json

  depends_on = [aws_s3_bucket_public_access_block.backups]

  lifecycle {
    prevent_destroy = true
  }
}

# Restriction history has a separate lifetime and permission boundary from
# artifacts and database backups. Retire exact versions only through a separate
# reviewed policy change after retiring every dependent recovery point.
locals {
  recovery_journal_prefix = var.recovery_journal_binding == null ? null : "recovery-journal/${var.recovery_journal_binding.environment_id}/${var.recovery_journal_binding.dataset_generation}/"
  recovery_journal_open   = local.recovery_journal_prefix != null && var.runtime_enabled && !var.runtime_access_fenced
  recovery_journal_writer = "arn:aws:iam::${local.account_id}:role/${local.workload_role_names["server"]}"
  recovery_journal_keys = local.recovery_journal_prefix == null ? [] : [
    for kind in ["reservations", "results"] : "${aws_s3_bucket.recovery_journal.arn}/${local.recovery_journal_prefix}${kind}/*"
  ]
}

resource "aws_s3_bucket" "recovery_journal" {
  bucket_prefix       = "${local.name}-journal-"
  object_lock_enabled = false
  force_destroy       = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "recovery_journal" {
  bucket = aws_s3_bucket.recovery_journal.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "recovery_journal" {
  bucket = aws_s3_bucket.recovery_journal.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "recovery_journal" {
  bucket = aws_s3_bucket.recovery_journal.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "recovery_journal" {
  bucket = aws_s3_bucket.recovery_journal.id

  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# No lifecycle expiration: a time limit alone cannot establish that all
# checkpoints, restored copies, keys and tombstones have been retired.
data "aws_iam_policy_document" "recovery_journal" {
  statement {
    sid       = "JournalPrincipalsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.recovery_journal.arn, "${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = concat([local.provisioning_role_arn], local.recovery_journal_open ? [local.recovery_journal_writer] : [])
    }
  }

  statement {
    sid       = "JournalWritesByActiveWriterOnly"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    dynamic "condition" {
      for_each = local.recovery_journal_open ? [local.recovery_journal_writer] : []
      content {
        test     = "ArnNotEquals"
        variable = "aws:PrincipalArn"
        values   = [condition.value]
      }
    }
  }

  # StringNotEquals rejects missing headers as well as other values. Do not
  # exempt multipart operations: the journal uses single conditional PUTs.
  statement {
    sid       = "ConditionalCreateOnly"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:if-none-match"
      values   = ["*"]
    }
  }

  statement {
    sid       = "AES256WritesOnly"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["AES256"]
    }
  }

  statement {
    sid       = "NoCopiedObjects"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Null"
      variable = "s3:x-amz-copy-source"
      values   = ["false"]
    }
  }

  statement {
    sid       = "NoHistoryDeletion"
    effect    = "Deny"
    actions   = ["s3:DeleteObject", "s3:DeleteObjectVersion", "s3:ReplicateDelete", "s3:ReplicateObject"]
    resources = ["${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  statement {
    sid    = "ProtectJournalBucketSettings"
    effect = "Deny"
    actions = [
      "s3:PutLifecycleConfiguration", "s3:PutBucketVersioning", "s3:PutReplicationConfiguration",
      "s3:PutEncryptionConfiguration", "s3:PutBucketPublicAccessBlock", "s3:PutBucketOwnershipControls", "s3:DeleteBucket",
    ]
    resources = [aws_s3_bucket.recovery_journal.arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }

  dynamic "statement" {
    for_each = local.recovery_journal_open ? [local.recovery_journal_prefix] : []
    content {
      sid         = "WriterOperationsOnly"
      effect      = "Deny"
      not_actions = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
      resources   = [aws_s3_bucket.recovery_journal.arn, "${aws_s3_bucket.recovery_journal.arn}/*"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [local.recovery_journal_writer]
      }
    }
  }

  dynamic "statement" {
    for_each = local.recovery_journal_open ? [local.recovery_journal_prefix] : []
    content {
      sid       = "WriterListPrefixOnly"
      effect    = "Deny"
      actions   = ["s3:ListBucket"]
      resources = [aws_s3_bucket.recovery_journal.arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [local.recovery_journal_writer]
      }

      condition {
        test     = "StringNotEquals"
        variable = "s3:prefix"
        values   = [statement.value]
      }
    }
  }

  statement {
    sid       = "TransportSecurity"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.recovery_journal.arn, "${aws_s3_bucket.recovery_journal.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "recovery_journal" {
  bucket = aws_s3_bucket.recovery_journal.id
  policy = data.aws_iam_policy_document.recovery_journal.json

  depends_on = [
    aws_s3_bucket_public_access_block.recovery_journal,
    aws_s3_bucket_ownership_controls.recovery_journal,
    aws_s3_bucket_server_side_encryption_configuration.recovery_journal,
    aws_s3_bucket_versioning.recovery_journal,
  ]

  lifecycle {
    prevent_destroy = true
  }
}

# Read the existing policies before removing runtime resources. The read must
# not depend on the managed policies: they must already be fenced, rather
# than updated as part of the runtime-off apply.
data "aws_s3_bucket_policy" "runtime_fence" {
  for_each = !var.runtime_enabled && var.runtime_access_fenced ? {
    artifacts        = aws_s3_bucket.artifacts.id
    backups          = aws_s3_bucket.backups.id
    recovery_journal = aws_s3_bucket.recovery_journal.id
  } : {}

  bucket = each.value
}
