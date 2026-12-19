#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Artifact bucket. It stays unversioned from creation: the server refuses to
# start with enabled or suspended versioning. Deleting the deployment requires
# an empty bucket, so retained artifacts are never removed implicitly.
resource "aws_s3_bucket" "artifacts" {
  bucket_prefix       = "${local.name}-artifacts-"
  object_lock_enabled = false
  force_destroy       = false
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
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
}
