#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Creates the S3 bucket for the OpenTofu state of terraform/aws, once per
# environment, with versioning, Block Public Access and SSE-S3:
#   create-aws-state-bucket.sh BUCKET REGION
# Run it with the deployment role's credentials. The bucket name starts with
# trove-<environment>-, where TROVE_ENVIRONMENT defaults to dev. An existing
# bucket of that name is checked and given the same settings.

set -euo pipefail

bucket=${1:?bucket name}
region=${2:?region}
environment=${TROVE_ENVIRONMENT:-dev}

if [[ ! "$bucket" =~ ^trove-${environment}-[a-z0-9-]+$ ]]; then
    echo "The bucket name must start with trove-${environment}- and contain no dots." >&2
    exit 2
fi

if aws s3api head-bucket --bucket "$bucket" --region "$region" >/dev/null 2>&1; then
    echo "Bucket $bucket exists; applying the settings."
else
    aws s3api create-bucket --bucket "$bucket" --region "$region" \
        --create-bucket-configuration "LocationConstraint=$region" >/dev/null
    aws s3api wait bucket-exists --bucket "$bucket" --region "$region"
    echo "Created bucket $bucket."
fi

aws s3api put-public-access-block --bucket "$bucket" --region "$region" \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket "$bucket" --region "$region" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-bucket-versioning --bucket "$bucket" --region "$region" \
    --versioning-configuration Status=Enabled
aws s3api put-bucket-tagging --bucket "$bucket" --region "$region" \
    --tagging "TagSet=[{Key=Project,Value=Trove},{Key=Environment,Value=$environment}]"
echo "Bucket $bucket has versioning, Block Public Access, SSE-S3 and the deployment tags."
