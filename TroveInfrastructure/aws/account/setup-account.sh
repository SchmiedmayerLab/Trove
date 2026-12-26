#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Prepares a dedicated AWS account for one Trove environment and produces an
# encrypted access key for the operator Mac.
#
# Run this where the AWS CLI is signed in as an administrator of the account:
# on your own Mac after `aws login`, or in AWS CloudShell. It needs bash, AWS
# CLI version 2, openssl and python3, and the files account-setup.yaml and
# spend_limit.py next to it. It refuses to run in any account other than the
# one named with --account.
#
# It deploys one CloudFormation stack, trove-ENVIRONMENT-account-setup. Every
# name in it starts with trove-ENVIRONMENT-:
#   - the IAM user -operator, which may only assume the provisioning role;
#   - the provisioning role -deployer with one-hour sessions, limited to one
#     region and to the services a Trove deployment uses;
#   - the permission boundary -boundary for every role that role creates;
#   - the GitHub deployment role -github-deploy, which GitHub Actions jobs of
#     one repository and GitHub environment receive through OpenID Connect, and
#     which can only invoke the function -deploy that OpenTofu creates later;
#   - a monthly budget with email alerts at 25, 50, 80 and 100 percent and at a
#     forecast of 100 percent, a daily alert, and a cost anomaly subscription;
#   - the spend limit function -spend-limit and its report topic.
# It also creates the versioned, encrypted OpenTofu state bucket
# trove-ENVIRONMENT-tofu-state-ACCOUNT, which is kept when the stack is deleted
# and used again by a later stack, like the hosted zone.
#
# AWS has no hard spending cap. The spend limit reacts to budget notifications,
# and cost data arrives 8 to 24 hours late, so each stage follows its threshold
# with that delay and the month can end above the budget.
#   Stage 1, at 80 percent: every EKS managed node group and Auto Scaling group
#     goes to zero, other running instances are stopped, and the provisioning
#     role can only read and remove. Data on the nodes themselves is lost. The
#     cluster, NAT gateways, load balancers, VPC endpoints, addresses and
#     volumes keep costing, about 6 USD a day for one small deployment
#     (estimate: cluster 2.40, NAT gateway 1.08, load balancer 0.54, two
#     interface endpoints in two zones 0.96, three addresses 0.36, 100 GiB of
#     volumes 0.27).
#   Stage 2, at 90 percent: NAT gateways, load balancers and interface VPC
#     endpoints are deleted and unassociated Elastic IPs are released. Public
#     addresses change when OpenTofu creates them again. The cluster, volumes,
#     buckets and secrets keep costing, about 3 USD a day (estimate). A cluster
#     with extended support would cost 14.40 USD a day in place of 2.40; the
#     provisioning role cannot create one.
# Clusters, volumes, snapshots, buckets, secrets and hosted zones are never deleted.
#
# Usage:
#   ./setup-account.sh --account ACCOUNT_NUMBER --alert-email ADDRESS
#                      [--transfer-certificate FILE]
#                      [--environment dev] [--region us-west-2] [--budget 500]
#                      [--daily-alert 25] [--source-cidr CIDR] [--dns-zone NAME]
#                      [--github-repository SchmiedmayerLab/Trove] [--resume] [--new-key]
#                      [--verify]
#
#   --account            Account number the AWS CLI must be signed in to. Required.
#   --transfer-certificate
#                        Certificate that create-transfer-key.sh wrote on the
#                        operator Mac. The operator's access key is encrypted to
#                        it. Required on the first run and with --new-key, and
#                        whenever the operator has no access key.
#   --alert-email        Address for the budget, anomaly and spend limit emails.
#                        Required on the first run. It receives one request to
#                        confirm the subscription to the spend limit reports.
#   --environment        Name of the environment (default dev). It is part of
#                        every resource name and of the GitHub environment name.
#   --region             Region the provisioning role is limited to (default
#                        us-west-2). It cannot be changed while the stack exists.
#   --budget             Monthly spend limit in USD for the whole account (default 500).
#   --daily-alert        Daily cost in USD above which an email is sent (default 25).
#                        An account holds one environment.
#   --source-cidr        Address range the provisioning role may be assumed from
#                        (default: any). Pass '' to remove the restriction again.
#   --dns-zone           Public Route 53 hosted zone for the deployment. An
#                        existing zone of this name is used; otherwise it is
#                        created. Its name servers are printed for a delegation
#                        request. The zone is kept when the stack is deleted.
#   --github-repository  Repository whose GitHub Actions jobs may deploy
#                        (default SchmiedmayerLab/Trove).
#   --resume             Let the provisioning role create and change resources again
#                        after the spend limit acted. A higher --budget does the same.
#   --new-key            Replace the operator's access key: create a new one and
#                        delete the existing ones. Without it, an existing key is
#                        kept and no credentials file is written.
#   --verify             Read back the existing account setup without changing it.
#                        Explicit configuration options must match the stack;
#                        omitted options use its recorded values. Incompatible
#                        with --resume, --new-key and --transfer-certificate.
#                        AWS CLI history must be disabled or unset.
#
# The script can be run again. It updates the stack, and options that are not
# given keep the values of the previous run. After --resume, scale the node
# groups up yourself; the stop applies again at the next threshold.
#
# Result: trove-ENVIRONMENT-aws-credentials.pem in the current directory. Only
# the operator Mac can decrypt it, so it may be sent over any channel.

set -euo pipefail
umask 077

ACCOUNT=""
ENVIRONMENT="dev"
REGION="us-west-2"
BUDGET=""
DAILY_ALERT=""
ALERT_EMAIL=""
DNS_ZONE=""
DNS_ZONE_GIVEN="no"
REPOSITORY=""
unset SOURCE_CIDR
RESUME="no"
NEW_KEY="no"
VERIFY="no"
TRANSFER_CERTIFICATE=""
HERE=$(cd "$(dirname "$0")" && pwd)

while [ $# -gt 0 ]; do
  case "$1" in
    --account) ACCOUNT="${2:?--account needs a value}"; shift 2 ;;
    --environment) ENVIRONMENT="${2:?--environment needs a value}"; shift 2 ;;
    --region) REGION="${2:?--region needs a value}"; shift 2 ;;
    --budget) BUDGET="${2:?--budget needs a value}"; shift 2 ;;
    --daily-alert) DAILY_ALERT="${2:?--daily-alert needs a value}"; shift 2 ;;
    --alert-email) ALERT_EMAIL="${2:?--alert-email needs a value}"; shift 2 ;;
    --source-cidr) SOURCE_CIDR="${2?--source-cidr needs a value}"; shift 2 ;;
    --dns-zone) DNS_ZONE="${2?--dns-zone needs a value}"; DNS_ZONE_GIVEN="yes"; shift 2 ;;
    --github-repository) REPOSITORY="${2:?--github-repository needs a value}"; shift 2 ;;
    --transfer-certificate) TRANSFER_CERTIFICATE="${2:?--transfer-certificate needs a value}"; shift 2 ;;
    --resume) RESUME="yes"; shift ;;
    --new-key) NEW_KEY="yes"; shift ;;
    --verify) VERIFY="yes"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ "$VERIFY" = "yes" ] && { [ "$RESUME" = "yes" ] || [ "$NEW_KEY" = "yes" ] || [ -n "$TRANSFER_CERTIFICATE" ]; }; then
  echo "--verify cannot be combined with --resume, --new-key or --transfer-certificate" >&2
  exit 2
fi
if [ "$VERIFY" = "no" ] && [ "$DNS_ZONE_GIVEN" = "yes" ] && [ -z "$DNS_ZONE" ]; then
  echo "--dns-zone needs a value" >&2
  exit 2
fi

case "$ACCOUNT" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
  *) echo "--account is required: the twelve-digit account number" >&2; exit 2 ;;
esac
# The same rule as the Environment parameter of the template.
[[ "$ENVIRONMENT" =~ ^[a-z][a-z0-9]{1,15}$ ]] ||
  { echo "--environment must be 2 to 16 lowercase letters and digits, starting with a letter" >&2; exit 2; }
DNS_ZONE=$(printf '%s' "${DNS_ZONE%.}" | tr '[:upper:]' '[:lower:]')
if [ -n "${SOURCE_CIDR-}" ] && ! python3 -c 'import ipaddress, sys
assert "/" in sys.argv[1]
ipaddress.ip_network(sys.argv[1])' "$SOURCE_CIDR" 2>/dev/null; then
  echo "--source-cidr must be an address range such as 203.0.113.7/32" >&2
  exit 2
fi
PREFIX="trove-$ENVIRONMENT"
STACK="$PREFIX-account-setup"
USER_NAME="$PREFIX-operator"
ROLE_NAME="$PREFIX-deployer"
STOP_POLICY="$PREFIX-spend-stop"
OUTPUT="$PREFIX-aws-credentials.pem"
STATE_BUCKET="$PREFIX-tofu-state-$ACCOUNT"
ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$ROLE_NAME"
STOP_ARN="arn:aws:iam::$ACCOUNT:policy/$STOP_POLICY"
GITHUB_PROVIDER_ARN="arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"

command -v aws >/dev/null || { echo "The AWS CLI is not installed" >&2; exit 1; }
case "$(aws --version 2>&1)" in aws-cli/2.*) ;; *) echo "AWS CLI version 2 is required" >&2; exit 1 ;; esac
command -v openssl >/dev/null || { echo "openssl is not installed" >&2; exit 1; }
python3 -c "" 2>/dev/null || { echo "python3 is not installed" >&2; exit 1; }
for FILE in account-setup.yaml spend_limit.py; do
  [ -f "$HERE/$FILE" ] || { echo "$FILE is missing next to this script" >&2; exit 1; }
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/trove-setup.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
export AWS_PAGER="" AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"

# The CLI records API responses before applying --query. Verify the effective
# profile's history setting before any account reads; do not change it.
if [ "$VERIFY" = "yes" ]; then
  HISTORY_STATUS=0
  HISTORY_SETTING=$(aws configure get cli_history 2>"$WORK/history.err") || HISTORY_STATUS=$?
  # configure get exits 1 with no output when the setting is absent. Any
  # diagnostic, other exit status or unrecognized value leaves history unverified.
  if [ -s "$WORK/history.err" ] || [[ "$HISTORY_STATUS:$HISTORY_SETTING" != "0:disabled" && "$HISTORY_STATUS:$HISTORY_SETTING" != "1:" ]]; then
    echo "Verification requires AWS CLI history to be disabled or unset in the active profile." >&2
    exit 1
  fi
fi

# The certificate of the transfer key in the operator Mac's Keychain, written
# by create-transfer-key.sh. Its fingerprint is that of the key's public half,
# which stays the same when create-transfer-key.sh writes a new certificate for
# the same key.
FINGERPRINT=""
if [ -n "$TRANSFER_CERTIFICATE" ]; then
  if ! openssl x509 -noout -in "$TRANSFER_CERTIFICATE" 2>/dev/null; then
    echo "$TRANSFER_CERTIFICATE is not a certificate. Use the file that create-transfer-key.sh wrote on the operator Mac." >&2
    exit 1
  fi
  cp "$TRANSFER_CERTIFICATE" "$WORK/transfer-cert.pem"
  FINGERPRINT=$(openssl x509 -noout -pubkey -in "$WORK/transfer-cert.pem" | openssl pkey -pubin -outform DER | openssl dgst -sha256)
  FINGERPRINT="SHA-256 ${FINGERPRINT##*= }"
fi

# Verification ends here, before setup preflight, key handling or any writes.
if [ "$VERIFY" = "yes" ]; then
  # Credential helpers and the CLI may emit sensitive diagnostics. Only the
  # requested account is needed for verification; do not report raw output.
  SIGNED_IN=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) ||
    { echo "Verification failed: the AWS CLI account identity could not be read." >&2; exit 1; }
  [ "$SIGNED_IN" = "$ACCOUNT" ] || { echo "Verification failed: the AWS CLI identity does not match the requested account." >&2; exit 1; }
  EXPECTED=("Environment=$ENVIRONMENT")
  [ -z "$BUDGET" ] || EXPECTED+=("Budget=$BUDGET")
  [ -z "$DAILY_ALERT" ] || EXPECTED+=("DailyAlert=$DAILY_ALERT")
  [ -z "$ALERT_EMAIL" ] || EXPECTED+=("AlertEmail=$ALERT_EMAIL")
  [ "$DNS_ZONE_GIVEN" = "no" ] || EXPECTED+=("DnsZone=$DNS_ZONE")
  [ -z "$REPOSITORY" ] || EXPECTED+=("GitHubRepository=$REPOSITORY")
  [ -z "${SOURCE_CIDR+x}" ] || EXPECTED+=("SourceCidr=$SOURCE_CIDR")
  python3 - "$ACCOUNT" "$ENVIRONMENT" "$REGION" "${EXPECTED[@]}" <<'PY'
import json
import re
import subprocess
import sys
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation

account, environment, region = sys.argv[1:4]
prefix = f"trove-{environment}"
stack_name = f"{prefix}-account-setup"
iam = f"arn:aws:iam::{account}"
deployer = f"{iam}:role/{prefix}-deployer"
github = f"{iam}:role/{prefix}-github-deploy"
operator = f"{iam}:user/{prefix}-operator"
provider = f"{iam}:oidc-provider/token.actions.githubusercontent.com"
bucket = f"{prefix}-tofu-state-{account}"
stop = f"{iam}:policy/{prefix}-spend-stop"


def require(condition, label):
    if not condition:
        sys.exit(f"Verification failed: {label}")


def read(label, *args, notification_not_found=False):
    # Keep raw responses and CLI errors out of the verification report.
    result = subprocess.run(["aws", *args, "--output", "json"], capture_output=True, text=True)
    # AWS Budgets reports a missing notification as an error or as an empty
    # response, for which the CLI prints nothing.
    if notification_not_found and (not result.stdout.strip() if result.returncode == 0 else re.search(
            r"\(NotFoundException\) when calling the DescribeSubscribersForNotification operation:", result.stderr)):
        return {"Subscribers": []}
    require(result.returncode == 0, f"{label} could not be read")
    try:
        response = json.loads(result.stdout)
    except ValueError:
        sys.exit(f"Verification failed: invalid response for {label}")
    # AWS CLI automatically follows service pagination for JSON output. A
    # continuation in its result means the read cannot prove completeness.
    if isinstance(response, dict):
        truncated = response.get("IsTruncated")
        present = response.get("IsTruncatedPresent", "IsTruncated" in response)
        require(all(response.get(key) in (None, "") for key in ("NextToken", "NextPageToken", "Marker"))
                and ((present is False and truncated is None) or (present is True and truncated is False)),
                f"{label} read is incomplete or pagination evidence is invalid")
    return response


def number(value):
    result = Decimal(str(value))
    require(result.is_finite(), "nonfinite numeric value")
    return result


def timestamp(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return datetime.fromtimestamp(value, timezone.utc)
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(result.tzinfo is not None, "budget period timezone")
    return result


def policy(value):
    # IAM and S3 may return singleton lists as scalars and reorder statements.
    if isinstance(value, dict):
        return {key: policy(item) for key, item in value.items()}
    if isinstance(value, list):
        items = sorted((policy(item) for item in value), key=lambda item: json.dumps(item, sort_keys=True))
        return items[0] if len(items) == 1 else items
    return value


def resource_policy(document, expected, label):
    require(document["Version"] == "2012-10-17", f"{label} policy version")
    # Cloud services generate statement IDs. They do not affect permission.
    statements = [{key: value for key, value in statement.items() if key != "Sid"}
                  for statement in document["Statement"]]
    require(policy(statements) == policy(expected), label)


try:
    stacks = read("account stack", "cloudformation", "describe-stacks", "--stack-name", stack_name)["Stacks"]
    require(len(stacks) == 1, "expected one account stack")
    stack = stacks[0]
    require(stack["StackName"] == stack_name and stack["StackId"].startswith(
        f"arn:aws:cloudformation:{region}:{account}:stack/{stack_name}/"), "stack identity")
    require(stack["StackStatus"] in ("CREATE_COMPLETE", "UPDATE_COMPLETE", "UPDATE_ROLLBACK_COMPLETE"),
            "stack is not in a completed state")
    parameters = {p["ParameterKey"]: p["ParameterValue"] for p in stack["Parameters"]}
    for argument in sys.argv[4:]:
        key, expected = argument.split("=", 1)
        actual = parameters[key]
        matches = number(actual) == number(expected) if key in ("Budget", "DailyAlert") else actual == expected
        require(matches, f"stack parameter {key}")
    require(all(number(parameters[key]) > 0 for key in ("Budget", "DailyAlert")), "positive budget amounts")
    outputs = {p["OutputKey"]: p["OutputValue"] for p in stack["Outputs"]}
    require(all(outputs.get(key) == value for key, value in (
        ("DeployerRoleArn", deployer), ("GitHubRoleArn", github), ("StateBucket", bucket))), "stack outputs")
    require(parameters["GitHubProviderArn"] in ("", provider), "GitHub provider identity")
    if parameters["DnsZone"]:
        zone_id = outputs["ZoneId"]
        require(parameters["DnsZoneId"] in ("", zone_id), "hosted zone identity")
        zone = read("hosted zone", "route53", "get-hosted-zone", "--id", zone_id)["HostedZone"]
        require(zone["Name"] == parameters["DnsZone"] + "." and zone["Config"]["PrivateZone"] is False, "public hosted zone")
    else:
        require("ZoneId" not in outputs and not parameters["DnsZoneId"], "unexpected hosted zone")
    print(f"Account {account}, environment {environment}, region {region}: {stack_name} ({stack['StackStatus']})")

    trust = {"Effect": "Allow", "Principal": {"AWS": operator}, "Action": "sts:AssumeRole"}
    if parameters["SourceCidr"]:
        trust["Condition"] = {"IpAddress": {"aws:SourceIp": parameters["SourceCidr"]}}
    github_trust = {"Effect": "Allow", "Principal": {"Federated": provider}, "Action": "sts:AssumeRoleWithWebIdentity",
                    "Condition": {"StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
                    "token.actions.githubusercontent.com:sub": f"repo:{parameters['GitHubRepository']}:environment:{environment}"}}}
    for arn, expected in ((deployer, trust), (github, github_trust)):
        name = arn.split("/")[-1]
        role = read(name, "iam", "get-role", "--role-name", name)["Role"]
        require(role["Arn"] == arn and type(role["MaxSessionDuration"]) is int and role["MaxSessionDuration"] == 3600,
                f"{name} identity and session duration")
        require(policy(role["AssumeRolePolicyDocument"]) == policy({"Version": "2012-10-17", "Statement": [expected]}),
                f"{name} trust")
    oidc = read("GitHub OIDC provider", "iam", "get-open-id-connect-provider", "--open-id-connect-provider-arn", provider)
    audiences = oidc["ClientIDList"]
    require(oidc["Url"] == "token.actions.githubusercontent.com" and isinstance(audiences, list)
            and all(isinstance(audience, str) for audience in audiences) and "sts.amazonaws.com" in audiences, "GitHub OIDC provider")
    for arn, expected in ((deployer, {f"{iam}:policy/{prefix}-boundary", f"{iam}:policy/{prefix}-deployer"}), (github, set())):
        name = arn.split("/")[-1]
        policies = read(name, "iam", "list-attached-role-policies", "--role-name", name)["AttachedPolicies"]
        require(isinstance(policies, list) and all(isinstance(p, dict) and isinstance(p.get("PolicyArn"), str) for p in policies),
                f"{name} attached policy evidence")
        attached = {p["PolicyArn"] for p in policies}
        require(len(attached) == len(policies), f"{name} duplicate attached policies")
        if arn == deployer:
            stopped = stop in attached
            attached.discard(stop)
        require(attached == expected, f"{name} attached policies")
    stop_policy = read("spend-stop managed policy", "iam", "get-policy", "--policy-arn", stop)["Policy"]
    require(stop_policy["Arn"] == stop and stop_policy["PolicyName"] == f"{prefix}-spend-stop"
            and stop_policy["Path"] == "/" and stop_policy["IsAttachable"] is True, "spend-stop managed policy identity and attachability")
    version_id = stop_policy["DefaultVersionId"]
    require(bool(re.fullmatch(r"v[1-9][0-9]*", version_id)), "spend-stop default version identity")
    version = read("spend-stop default version", "iam", "get-policy-version", "--policy-arn", stop,
                   "--version-id", version_id)["PolicyVersion"]
    statements = version["Document"]["Statement"]
    require(version["VersionId"] == version_id and version["IsDefaultVersion"] is True
            and version["Document"]["Version"] == "2012-10-17"
            and (isinstance(statements, dict) and bool(statements) or isinstance(statements, list) and bool(statements)
                 and all(isinstance(statement, dict) and bool(statement) for statement in statements)),
            "spend-stop default version availability")
    operator_name, deployer_name, github_name = (arn.split("/")[-1] for arn in (operator, deployer, github))
    require(read("operator identity", "iam", "get-user", "--user-name", operator_name)["User"]["Arn"] == operator,
            "operator identity")
    require(read("operator groups", "iam", "list-groups-for-user", "--user-name", operator_name)["Groups"] == []
            and read("operator attached policies", "iam", "list-attached-user-policies", "--user-name", operator_name)["AttachedPolicies"] == [],
            "operator groups and attached policies")
    require(read("provisioning inline policies", "iam", "list-role-policies", "--role-name", deployer_name)["PolicyNames"] == [],
            "unexpected provisioning inline policies")
    for kind, name, policy_name, statements in (
        ("user", operator_name, "assume-deployer", [
            {"Effect": "Allow", "Action": "sts:AssumeRole", "Resource": deployer},
            {"Effect": "Deny", "Action": ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"], "NotResource": deployer}]),
        ("role", github_name, "invoke-deploy", [
            {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": f"arn:aws:lambda:{region}:{account}:function:{prefix}-deploy"}]),
    ):
        args = (f"--{kind}-name", name)
        require(read(name, "iam", f"list-{kind}-policies", *args)["PolicyNames"] == [policy_name], f"{name} inline policy names")
        document = read(name, "iam", f"get-{kind}-policy", *args, "--policy-name", policy_name)["PolicyDocument"]
        require(policy(document) == policy({"Version": "2012-10-17", "Statement": statements}), f"{name} inline policy")
    keys = read("operator access key status", "iam", "list-access-keys", "--user-name", operator_name,
                "--query", "{AccessKeyMetadata:AccessKeyMetadata[].{Status:Status},NextToken:NextToken,Marker:Marker,IsTruncatedPresent:contains(keys(@), 'IsTruncated'),IsTruncated:IsTruncated}")["AccessKeyMetadata"]
    require(isinstance(keys, list) and all(isinstance(key, dict) and key.get("Status") in ("Active", "Inactive", "Expired") for key in keys),
            "operator access key status evidence")
    require(any(key["Status"] == "Active" for key in keys), "operator has no active access key")
    print("Verified operator and GitHub inline policies, active key status, deployment role trust, OIDC audience and managed policy attachments.")
    print(f"Spend-stop policy: {'attached' if stopped else 'detached'}.")

    def s3(operation):
        return read(f"state bucket {operation}", "s3api", operation, "--bucket", bucket, "--expected-bucket-owner", account)

    location = s3("get-bucket-location")["LocationConstraint"]
    require(({None: "us-east-1", "EU": "eu-west-1"}.get(location, location)) == region, "state bucket region")
    require(s3("get-bucket-versioning")["Status"] == "Enabled", "state bucket versioning")
    expected_block = {"BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets"}
    block = s3("get-public-access-block")["PublicAccessBlockConfiguration"]
    require(isinstance(block, dict) and block.keys() == expected_block and all(block[key] is True for key in expected_block),
            "state bucket public access block")
    rules = s3("get-bucket-encryption")["ServerSideEncryptionConfiguration"]["Rules"]
    require(len(rules) == 1 and rules[0]["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"] == "AES256", "state bucket encryption")
    require(s3("get-bucket-ownership-controls")["OwnershipControls"]["Rules"] == [{"ObjectOwnership": "BucketOwnerEnforced"}],
            "state bucket ownership")
    rules = s3("get-bucket-lifecycle-configuration")["Rules"]
    require(len(rules) == 1 and rules[0]["Status"] == "Enabled" and rules[0].get("Filter", {}) in ({}, {"Prefix": ""})
            and rules[0].get("Prefix", "") == "" and rules[0].get("NoncurrentVersionExpiration") == {"NoncurrentDays": 90}
            and rules[0].get("Expiration") == {"ExpiredObjectDeleteMarker": True}
            and rules[0]["Expiration"]["ExpiredObjectDeleteMarker"] is True
            and not any(rules[0].get(key) for key in ("Transitions", "NoncurrentVersionTransitions", "AbortIncompleteMultipartUpload")),
            "state bucket version retention")
    bucket_arn = f"arn:aws:s3:::{bucket}"
    principal = {"ArnLike": {"aws:PrincipalArn": [f"{iam}:role/{prefix}-*", operator]}}
    statements = [
        {"Sid": "SecureTransport", "Effect": "Deny", "Principal": "*", "Action": "s3:*",
         "Resource": [bucket_arn, bucket_arn + "/*"], "Condition": {"Bool": {"aws:SecureTransport": "false"}}},
        {"Sid": "BucketSettingsByAdministrators", "Effect": "Deny", "Principal": "*",
         "Action": ["s3:Put*", "s3:Delete*", "s3:CreateBucketMetadata*", "s3:UpdateBucketMetadata*"],
         "Resource": bucket_arn, "Condition": principal},
        {"Sid": "StateHistoryByAdministrators", "Effect": "Deny", "Principal": "*", "Action": "s3:DeleteObjectVersion",
         "Resource": bucket_arn + "/*", "Condition": principal},
    ]
    require(policy(json.loads(s3("get-bucket-policy")["Policy"])) == policy({"Version": "2012-10-17", "Statement": statements}),
            "state bucket policy")
    print("Verified state bucket ownership, region, encryption, versioning, public access, retention and policy.")

    email = parameters["AlertEmail"]
    require(bool(email), "alert address configured")
    stage_topics = [f"arn:aws:sns:{region}:{account}:{prefix}-spend-stage-{stage}" for stage in (1, 2)]
    report_topic = f"arn:aws:sns:{region}:{account}:{prefix}-spend-reports"
    spend_function = f"arn:aws:lambda:{region}:{account}:function:{prefix}-spend-limit"
    configurations = (
        ("MonthlyBudget", "MONTHLY", "Budget", [("ACTUAL", threshold, "EMAIL", email) for threshold in (25, 50, 80, 100)]
         + [("FORECASTED", 100, "EMAIL", email)]),
        ("StopBudget", "MONTHLY", "Budget", [("ACTUAL", threshold, "SNS", topic) for threshold, topic in zip((80, 90), stage_topics)]),
        ("DailyBudget", "DAILY", "DailyAlert", [("ACTUAL", 100, "EMAIL", email)]),
    )
    # The template overrides credits and refunds; the other CostTypes use AWS
    # Budgets' documented defaults. Verify both explicit overrides and inclusions.
    cost_types = dict.fromkeys(("IncludeTax", "IncludeSubscription", "IncludeUpfront", "IncludeRecurring",
                               "IncludeOtherSubscription", "IncludeSupport", "IncludeDiscount"), True)
    cost_types.update(IncludeCredit=False, IncludeRefund=False, UseBlended=False, UseAmortized=False)
    excluded_records = {"Not": {"Dimensions": {"Key": "RECORD_TYPE", "Values": ["Credit", "Refund"], "MatchOptions": ["EQUALS"]}}}
    excluded_records_without_option = {"Not": {"Dimensions": {"Key": "RECORD_TYPE", "Values": ["Credit", "Refund"]}}}
    now = datetime.now(timezone.utc)
    for logical_id, period, parameter, expected in configurations:
        resource = read(logical_id, "cloudformation", "describe-stack-resource", "--stack-name", stack_name,
                        "--logical-resource-id", logical_id)["StackResourceDetail"]
        require(resource["ResourceType"] == "AWS::Budgets::Budget", f"{logical_id} resource type")
        name = resource["PhysicalResourceId"]
        args = ("--account-id", account, "--budget-name", name)
        budget = read(logical_id, "budgets", "describe-budget", *args, "--no-show-filter-expression")["Budget"]
        detailed = read(logical_id, "budgets", "describe-budget", *args, "--show-filter-expression")["Budget"]
        require(all(detailed.get(key) == budget.get(key) for key in (
            "BudgetName", "BudgetType", "TimeUnit", "BudgetLimit", "TimePeriod", "LastUpdatedTime")), f"{logical_id} readback consistency")
        require(budget["BudgetName"] == name and budget["BudgetType"] == "COST" and budget["TimeUnit"] == period
                and budget["BudgetLimit"]["Unit"] == "USD" and number(budget["BudgetLimit"]["Amount"]) == number(parameters[parameter]),
                f"{logical_id} amount and period type")
        period_dates = budget["TimePeriod"]
        require(timestamp(period_dates["Start"]) <= now < timestamp(period_dates["End"]), f"{logical_id} active period")
        require(all(budget["CostTypes"].get(key) is value for key, value in cost_types.items()), f"{logical_id} cost inclusion")
        if "CostTypes" in detailed:
            require(all(detailed["CostTypes"].get(key) is value for key, value in cost_types.items()), f"{logical_id} detailed cost inclusion")
        # ShowFilterExpression can expose the credit/refund exclusions as a
        # record-type filter. No other filtering or alternate cost basis is valid.
        for description in (budget, detailed):
            health = description.get("HealthStatus")
            require(health is None or (health.get("Status") == "HEALTHY" and not health.get("StatusReason")), f"{logical_id} health status")
            expression = description.get("FilterExpression")
            require(description.get("CostFilters") in (None, {}) and (expression in (None, {}) or policy(expression) in (
                policy(excluded_records), policy(excluded_records_without_option))) and description.get("Metrics") in (None, [], ["UnblendedCost"])
                and not description.get("BillingViewArn") and description.get("BudgetLimitDimensions") in (None, [])
                and description.get("SpendAttributions") in (None, []) and description.get("PlannedBudgetLimits") in (None, {})
                and description.get("AutoAdjustData") is None, f"{logical_id} account-wide fixed budget scope")
        notifications = read(logical_id, "budgets", "describe-notifications-for-budget", *args)["Notifications"]
        actual = []
        for notification in notifications:
            selector = {key: notification[key] for key in ("NotificationType", "ComparisonOperator", "Threshold")}
            require(isinstance(selector["Threshold"], (int, float)) and not isinstance(selector["Threshold"], bool)
                    and selector["ComparisonOperator"] == "GREATER_THAN" and notification.get("ThresholdType", "PERCENTAGE") == "PERCENTAGE",
                    f"{logical_id} threshold type")
            selector["ThresholdType"] = "PERCENTAGE"
            subscribers = read(logical_id, "budgets", "describe-subscribers-for-notification", *args,
                               "--notification", json.dumps(selector))["Subscribers"]
            require(len(subscribers) == 1, f"{logical_id} subscriber count")
            # ThresholdType is optional in the notification response. Establish
            # the percentage identity by looking it up explicitly and rejecting
            # a competing absolute notification with the same numeric threshold.
            if "ThresholdType" not in notification:
                absolute = dict(selector, ThresholdType="ABSOLUTE_VALUE")
                competing = read(logical_id, "budgets", "describe-subscribers-for-notification", *args,
                                 "--notification", json.dumps(absolute), notification_not_found=True)["Subscribers"]
                require(isinstance(competing, list) and not competing, f"{logical_id} ambiguous threshold type")
            actual.append((selector["NotificationType"], number(selector["Threshold"]), subscribers[0]["SubscriptionType"], subscribers[0]["Address"]))
        require(sorted(actual) == sorted(expected), f"{logical_id} notifications and subscribers")
    for topic, protocol, endpoint in [(topic, "lambda", spend_function) for topic in stage_topics] + [(report_topic, "email", email)]:
        attributes = read("spend topic", "sns", "get-topic-attributes", "--topic-arn", topic)["Attributes"]
        require(attributes["TopicArn"] == topic and attributes["Owner"] == account, "spend topic identity")
        require(attributes.get("SubscriptionsConfirmed", "1") == "1" and attributes.get("SubscriptionsPending", "0") == "0",
                "spend topic subscription counts")
        if topic in stage_topics:
            require(not attributes.get("KmsMasterKeyId") and attributes.get("FifoTopic", "false") == "false", "spend stage topic configuration")
            resource_policy(json.loads(attributes["Policy"]), [{"Effect": "Allow", "Principal": {"Service": "budgets.amazonaws.com"},
                "Action": "sns:Publish", "Resource": topic, "Condition": {"StringEquals": {"aws:SourceAccount": account}}}],
                "spend stage topic policy")
        subscriptions = read("spend topic subscription", "sns", "list-subscriptions-by-topic", "--topic-arn", topic)["Subscriptions"]
        require(isinstance(subscriptions, list) and len(subscriptions) == 1 and subscriptions[0]["Protocol"] == protocol and subscriptions[0]["Endpoint"] == endpoint
                and subscriptions[0]["TopicArn"] == topic and subscriptions[0]["Owner"] == account
                and re.fullmatch(re.escape(topic) + r":[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}", subscriptions[0]["SubscriptionArn"]),
                "confirmed spend topic subscription")
        arn = subscriptions[0]["SubscriptionArn"]
        attributes = read("spend subscription attributes", "sns", "get-subscription-attributes", "--subscription-arn", arn)["Attributes"]
        # PendingConfirmation is optional in the SNS attribute map. The concrete
        # subscription ARN, successful lookup and listed endpoint establish its
        # identity; any conflicting attribute or pending state invalidates it.
        require(attributes["SubscriptionArn"] == arn and attributes["TopicArn"] == topic and attributes["Owner"] == account
                and attributes.get("PendingConfirmation", "false") == "false" and attributes.get("Protocol", protocol) == protocol
                and attributes.get("Endpoint", endpoint) == endpoint and json.loads(attributes.get("FilterPolicy", "{}")) == {}
                and attributes.get("RawMessageDelivery", "false") == "false", "confirmed unfiltered spend subscription")
    # The CLI omits JSON output for an empty response. Project an explicit
    # presence flag so an unreserved function differs from an invalid value.
    concurrency = read("spend limit concurrency", "lambda", "get-function-concurrency", "--function-name", spend_function,
                       "--query", "{ReservationPresent:contains(keys(@), 'ReservedConcurrentExecutions'),ReservedConcurrentExecutions:ReservedConcurrentExecutions}")
    require(isinstance(concurrency, dict) and concurrency.keys() == {"ReservationPresent", "ReservedConcurrentExecutions"},
            "spend limit concurrency evidence")
    reserved = concurrency["ReservedConcurrentExecutions"]
    require((concurrency["ReservationPresent"] is False and reserved is None) or
            (concurrency["ReservationPresent"] is True and type(reserved) is int and reserved > 0),
            "spend limit reserved concurrency must be positive when present")
    # Lambda has no server-side field selector for environment variables. The
    # history guard above protects its response; project only the nonsecret
    # fields declared for the spend-limit function and never report their values.
    variables = {"DEPLOYER_ROLE": deployer_name, "STOP_POLICY_ARN": stop, "STAGE_1_TOPIC": stage_topics[0],
                 "STAGE_2_TOPIC": stage_topics[1], "REPORT_TOPIC": report_topic, "DEPLOY_FUNCTION": f"{prefix}-deploy"}
    projection = ",".join(f"{key}:Environment.Variables.{key}" for key in variables)
    metadata = "FunctionArn:FunctionArn,Role:Role,State:State,LastUpdateStatus:LastUpdateStatus,Runtime:Runtime,Handler:Handler,Timeout:Timeout,MemorySize:MemorySize"
    function = read("spend limit function", "lambda", "get-function-configuration", "--function-name", spend_function,
                    "--query", f"{{{metadata},Variables:{{{projection}}},EnvironmentError:Environment.Error.ErrorCode}}")
    require(function == {"FunctionArn": spend_function, "Role": f"{iam}:role/{prefix}-spend-limit", "State": "Active",
                         "LastUpdateStatus": "Successful", "Runtime": "python3.13", "Handler": "index.handler", "Timeout": 900,
                         "MemorySize": 256, "Variables": variables, "EnvironmentError": None}, "spend limit function configuration and readiness")
    invocation = read("spend limit invocation policy", "lambda", "get-policy", "--function-name", spend_function)
    document = json.loads(invocation["Policy"])
    require(document["Version"] == "2012-10-17", "spend limit invocation policy version")
    permissions = []
    for statement in document["Statement"]:
        # Lambda generates the Sid and expresses SourceArn as ArnLike (an
        # equivalent ArnEquals with an exact ARN is also sufficient).
        expected = {"Effect": "Allow", "Principal": {"Service": "sns.amazonaws.com"}, "Action": "lambda:InvokeFunction",
                    "Resource": spend_function}
        require(policy({key: value for key, value in statement.items() if key not in ("Sid", "Condition")}) == policy(expected),
                "spend limit invocation principal and action")
        (condition_operator, condition), = statement["Condition"].items()
        (condition_key, source), = condition.items()
        require(condition_operator in ("ArnLike", "ArnEquals") and condition_key.lower() == "aws:sourcearn" and isinstance(source, str),
                "spend limit invocation source condition")
        permissions.append(source)
    require(sorted(permissions) == sorted(stage_topics), "spend limit invocation permissions for both stages")
    event = read("spend limit asynchronous configuration", "lambda", "get-function-event-invoke-config", "--function-name", spend_function,
                 "--qualifier", "$LATEST")
    require(event["FunctionArn"] == spend_function + ":$LATEST" and event["MaximumRetryAttempts"] == 2
            and event["DestinationConfig"]["OnFailure"] == {"Destination": report_topic}
            and not event["DestinationConfig"].get("OnSuccess", {}).get("Destination"), "spend limit retry and failure report configuration")
    subscriptions = read("cost anomaly subscriptions", "ce", "get-anomaly-subscriptions")["AnomalySubscriptions"]
    subscriptions = [s for s in subscriptions if s["SubscriptionName"] == f"{prefix}-anomalies"]
    require(len(subscriptions) == 1, "cost anomaly subscription identity")
    subscription = subscriptions[0]
    require(subscription["Frequency"] == "DAILY" and len(subscription["Subscribers"]) == 1
            and subscription["Subscribers"][0]["Type"] == "EMAIL" and subscription["Subscribers"][0]["Address"] == email
            and subscription["Subscribers"][0].get("Status") == "CONFIRMED"
            and subscription["ThresholdExpression"] == {"Dimensions": {"Key": "ANOMALY_TOTAL_IMPACT_ABSOLUTE",
                "MatchOptions": ["GREATER_THAN_OR_EQUAL"], "Values": ["10"]}}, "cost anomaly subscription configuration")
    monitors = subscription["MonitorArnList"]
    require(len(monitors) == 1 and parameters["AnomalyMonitorArn"] in ("", monitors[0]), "cost anomaly monitor identity")
    monitor_list = read("cost anomaly monitor", "ce", "get-anomaly-monitors", "--monitor-arn-list", monitors[0])["AnomalyMonitors"]
    require(len(monitor_list) == 1 and monitor_list[0]["MonitorArn"] == monitors[0]
            and monitor_list[0]["MonitorType"] == "DIMENSIONAL" and monitor_list[0]["MonitorDimension"] == "SERVICE"
            and (parameters["AnomalyMonitorArn"] or monitor_list[0]["MonitorName"] == f"{prefix}-services"), "service cost anomaly monitor")
    print(f"Verified monthly budget ({parameters['Budget']} USD), daily alert ({parameters['DailyAlert']} USD), "
          "80/90 percent stop thresholds, spend-stage delivery configuration and confirmed cost anomaly subscription.")
except (KeyError, IndexError, TypeError, ValueError, AttributeError, OverflowError, OSError, InvalidOperation):
    sys.exit("Verification failed: missing or invalid configuration in AWS readback")

print("Account setup readback passed. Live authorization and spend-stage execution require separate checks.")
PY
  exit 0
fi

IDENTITY=$(aws sts get-caller-identity --query '[Account, Arn]' --output text) ||
  { echo "The AWS CLI is not signed in; run: aws login" >&2; exit 1; }
SIGNED_IN=$(echo "$IDENTITY" | cut -f1)
CALLER=$(echo "$IDENTITY" | cut -f2)
if [ "$SIGNED_IN" != "$ACCOUNT" ]; then
  echo "The AWS CLI is signed in to account $SIGNED_IN, not $ACCOUNT. Nothing was changed." >&2
  exit 1
fi

# Preflight. The account belongs to an organization whose policies can refuse
# calls that an administrator is otherwise allowed to make. These calls only
# read. What the organization refuses to create shows when the stack is
# deployed, and is then printed with the resource and the reason.
REFUSED="no"
probe() {
  local LABEL="$1"
  shift
  if ! "$@" >"$WORK/probe.out" 2>"$WORK/probe.err"; then
    REFUSED="yes"
    echo "Refused: $LABEL" >&2
    sed 's/^/  /' "$WORK/probe.err" >&2
  fi
}
# Counts the entries of the JSON list a probe printed.
count() {
  python3 -c 'import json, sys
print(len(json.load(open(sys.argv[1]))))' "$WORK/probe.out" 2>/dev/null || echo "unknown"
}

STACK_STATUS=""
if aws cloudformation describe-stacks --stack-name "$STACK" --output json >"$WORK/stack.json" 2>"$WORK/probe.err"; then
  STACK_STATUS=$(python3 -c 'import json, sys
print(json.load(open(sys.argv[1]))["Stacks"][0]["StackStatus"])' "$WORK/stack.json")
elif ! grep -q "does not exist" "$WORK/probe.err"; then
  REFUSED="yes"
  echo "Refused: reading CloudFormation stacks in $REGION" >&2
  sed 's/^/  /' "$WORK/probe.err" >&2
fi
# A stack whose first creation failed or never started holds nothing that is in
# use. It cannot be updated, so it is deleted before the deployment and treated
# as absent until then. A hosted zone it created is kept and found again below.
EMPTY_STACK=""
case "$STACK_STATUS" in
  ROLLBACK_COMPLETE|REVIEW_IN_PROGRESS)
    EMPTY_STACK="$STACK_STATUS"
    STACK_STATUS="" ;;
  ROLLBACK_FAILED|UPDATE_ROLLBACK_FAILED)
    echo "The stack $STACK is in $STACK_STATUS: a change failed and CloudFormation could not undo it." >&2
    echo "Look at its events for the resource that blocks the rollback. After fixing that, continue the rollback" >&2
    echo "(UPDATE_ROLLBACK_FAILED) or delete the stack (ROLLBACK_FAILED), and run this script again:" >&2
    echo "  aws cloudformation describe-stack-events --region $REGION --stack-name $STACK" >&2
    echo "  aws cloudformation continue-update-rollback --region $REGION --stack-name $STACK" >&2
    exit 1 ;;
  DELETE_FAILED)
    echo "The stack $STACK is in DELETE_FAILED: a deletion was started and could not finish." >&2
    echo "Look at its events, remove what blocks it, delete the stack, and run this script again:" >&2
    echo "  aws cloudformation describe-stack-events --region $REGION --stack-name $STACK" >&2
    exit 1 ;;
  *IN_PROGRESS)
    echo "The stack $STACK is changing ($STACK_STATUS). Run this script again when that has finished." >&2
    exit 1 ;;
esac
# An account holds one environment, and IAM names are global. A provisioning role
# of another environment, or this environment's role without a stack in this
# region, means the account is already set up differently.
if [ -z "$STACK_STATUS" ] && [ -z "$EMPTY_STACK" ] && [ "$REFUSED" = "no" ]; then
  probe "listing IAM roles" aws iam list-roles --output text \
    --query "Roles[?starts_with(RoleName, 'trove-') && ends_with(RoleName, '-deployer')].RoleName"
  for EXISTING in $(tr '\t' ' ' <"$WORK/probe.out"); do
    if [ "$EXISTING" = "$ROLE_NAME" ]; then
      echo "The role $ROLE_NAME exists, but $REGION has no stack $STACK." >&2
      echo "The environment was set up in another region. Use that --region, or delete that stack first." >&2
    else
      echo "This account already holds another environment: the role $EXISTING exists." >&2
      echo "An account holds one environment. Use that --environment, or a separate account for $ENVIRONMENT." >&2
    fi
    exit 1
  done
fi

# Prints a parameter of the previous run, or nothing.
previous() {
  [ -n "$STACK_STATUS" ] || return 0
  python3 -c 'import json, sys
parameters = json.load(open(sys.argv[1]))["Stacks"][0].get("Parameters", [])
print(next((p["ParameterValue"] for p in parameters if p["ParameterKey"] == sys.argv[2]), ""))' "$WORK/stack.json" "$1"
}
# Sets OWNED to the id of a resource the stack created, or to nothing. What
# exists in the account without belonging to the stack is passed to the stack
# to be used. Any failure other than "does not exist" stops the run: taking a
# resource of the stack for a foreign one would make the stack delete it.
owned() {
  OWNED=""
  [ -n "$STACK_STATUS" ] || return 0
  if ! OWNED=$(aws cloudformation describe-stack-resource --stack-name "$STACK" --logical-resource-id "$1" \
      --query StackResourceDetail.PhysicalResourceId --output text 2>"$WORK/probe.err"); then
    OWNED=""
    if ! grep -q "does not exist" "$WORK/probe.err"; then
      echo "The stack's resource $1 could not be read. Nothing was changed; run this script again." >&2
      sed 's/^/  /' "$WORK/probe.err" >&2
      exit 1
    fi
  fi
}
# With cli_history enabled, the AWS CLI records the responses of its calls,
# which would include the new access key, in ~/.aws/cli/history.
history_is_off() {
  [ "$(aws configure get cli_history 2>/dev/null || true)" != "enabled" ] && return 0
  echo "The AWS CLI setting cli_history is enabled, so the CLI would record the new access key on this machine." >&2
  echo "Turn it off and run this script again:  aws configure set cli_history disabled" >&2
  return 1
}
# Explains that a new access key needs the transfer certificate.
certificate_is_given() {
  [ -z "$FINGERPRINT" ] || return 0
  echo "A new access key for the operator is encrypted to the transfer key. Pass the certificate that" >&2
  echo "create-transfer-key.sh wrote on the operator Mac with --transfer-certificate FILE." >&2
  return 1
}
# Checks what a new access key needs.
key_can_be_created() {
  if [ -e "$OUTPUT" ] || [ -L "$OUTPUT" ]; then
    echo "$OUTPUT already exists; move it away first" >&2
    return 1
  fi
  certificate_is_given && history_is_off
}
# A first run and --new-key create a key, and so does a rerun when the operator
# has none. Check what that needs before anything is changed.
CREATES_KEY="$NEW_KEY"
[ -n "$STACK_STATUS" ] || CREATES_KEY="yes"
if [ "$CREATES_KEY" = "no" ]; then
  if ! OPERATOR_KEYS=$(aws iam list-access-keys --user-name "$USER_NAME" \
      --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>"$WORK/probe.err"); then
    echo "Refused: listing the access keys of $USER_NAME" >&2
    sed 's/^/  /' "$WORK/probe.err" >&2
    exit 1
  fi
  [ -n "$OPERATOR_KEYS" ] || CREATES_KEY="yes"
fi
[ "$CREATES_KEY" = "no" ] || key_can_be_created || exit 1
PREVIOUS_BUDGET=$(previous Budget)
BUDGET=${BUDGET:-${PREVIOUS_BUDGET:-500}}
DAILY_ALERT=${DAILY_ALERT:-$(previous DailyAlert)}
DAILY_ALERT=${DAILY_ALERT:-25}
ALERT_EMAIL=${ALERT_EMAIL:-$(previous AlertEmail)}
SOURCE_CIDR=${SOURCE_CIDR-$(previous SourceCidr)}
REPOSITORY=${REPOSITORY:-$(previous GitHubRepository)}
REPOSITORY=${REPOSITORY:-SchmiedmayerLab/Trove}
PREVIOUS_ZONE=$(previous DnsZone)
DNS_ZONE=${DNS_ZONE:-$PREVIOUS_ZONE}
for NUMBER in "$BUDGET" "$DAILY_ALERT" "${PREVIOUS_BUDGET:-0}"; do
  case "$NUMBER" in ''|*[!0-9]*) echo "--budget and --daily-alert must be whole numbers of USD" >&2; exit 2 ;; esac
done
if [ "$BUDGET" -eq 0 ] || [ "$DAILY_ALERT" -eq 0 ]; then
  echo "--budget and --daily-alert must be above zero" >&2
  exit 2
fi
[ -n "$ALERT_EMAIL" ] || { echo "--alert-email is required" >&2; exit 2; }
if [ -n "$PREVIOUS_ZONE" ] && [ "$DNS_ZONE" != "$PREVIOUS_ZONE" ]; then
  echo "The stack already uses the hosted zone $PREVIOUS_ZONE; it cannot be changed to another one." >&2
  exit 2
fi
[ "$BUDGET" -gt "${PREVIOUS_BUDGET:-$BUDGET}" ] && RESUME="yes"

probe "reading the IAM account summary" aws iam get-account-summary
probe "listing availability zones in $REGION; the region may not be allowed" aws ec2 describe-availability-zones
probe "listing running instances in $REGION" aws ec2 describe-instances --output json \
  --filters Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId'
INSTANCES=$(count)
probe "listing EKS clusters in $REGION" aws eks list-clusters --output json --query clusters
CLUSTERS=$(count)
probe "listing Lambda functions in $REGION" aws lambda list-functions --max-items 1
probe "listing SNS topics in $REGION" aws sns list-topics
probe "reading budgets; the organization may not share billing data with this account" \
  aws budgets describe-budgets --account-id "$ACCOUNT" --max-results 1
# An account can have one service-level anomaly monitor. One that already exists is used.
probe "reading cost anomaly monitors; Cost Explorer may not be enabled for this account" \
  aws ce get-anomaly-monitors --output text --query \
  "AnomalyMonitors[?MonitorType=='DIMENSIONAL' && MonitorDimension=='SERVICE' && MonitorName!='$PREFIX-services'].MonitorArn | [0]"
ANOMALY_MONITOR=$(cat "$WORK/probe.out")
[ "$ANOMALY_MONITOR" = "None" ] && ANOMALY_MONITOR=""
# An account can have one OIDC provider for GitHub Actions.
probe "listing IAM OIDC providers" aws iam list-open-id-connect-providers --output text \
  --query "OpenIDConnectProviderList[?Arn=='$GITHUB_PROVIDER_ARN'].Arn"
GITHUB_PROVIDER=$(cat "$WORK/probe.out")
owned GitHubProvider
[ -z "$OWNED" ] || GITHUB_PROVIDER=""
if [ -n "$GITHUB_PROVIDER" ]; then
  probe "reading the existing OIDC provider for GitHub Actions" aws iam get-open-id-connect-provider \
    --open-id-connect-provider-arn "$GITHUB_PROVIDER" --query ClientIDList --output text
  if [ "$REFUSED" = "no" ] && ! tr '\t' '\n' <"$WORK/probe.out" | grep -qx sts.amazonaws.com; then
    echo "The existing OIDC provider for GitHub Actions does not list the audience sts.amazonaws.com. Add it first:" >&2
    echo "  aws iam add-client-id-to-open-id-connect-provider --open-id-connect-provider-arn $GITHUB_PROVIDER --client-id sts.amazonaws.com" >&2
    exit 1
  fi
fi
# A second public zone of the same name is never created. The zones are looked
# up by name whatever the state of the stack, because a zone outlives the stack
# that created it, also when a first run failed. One that the stack does not
# hold is passed to the stack to be used.
ZONE_ID=""
if [ -n "$DNS_ZONE" ]; then
  probe "listing Route 53 hosted zones" aws route53 list-hosted-zones-by-name --dns-name "$DNS_ZONE." --output text \
    --query "HostedZones[?Name=='$DNS_ZONE.' && !Config.PrivateZone].Id"
  ZONE_ID=$(tr '\t' ' ' <"$WORK/probe.out" | sed 's|/hostedzone/||g')
  case "$ZONE_ID" in
    *" "*)
      echo "More than one public hosted zone is named $DNS_ZONE: $ZONE_ID." >&2
      echo "Keep the delegated one and delete the others; then run this script again." >&2
      exit 1 ;;
  esac
  owned Zone
  [ -z "$ZONE_ID" ] || [ "$OWNED" != "$ZONE_ID" ] || ZONE_ID=""
fi
# The state bucket outlives the stack like the zone. One that the stack does
# not hold is passed to the stack to be used.
STATE_BUCKET_EXISTS="false"
if aws s3api head-bucket --bucket "$STATE_BUCKET" >/dev/null 2>"$WORK/probe.err"; then
  STATE_BUCKET_EXISTS="true"
elif ! grep -q "(404)" "$WORK/probe.err"; then
  REFUSED="yes"
  echo "Refused: reading the state bucket $STATE_BUCKET" >&2
  sed 's/^/  /' "$WORK/probe.err" >&2
fi
owned StateBucket
[ "$OWNED" != "$STATE_BUCKET" ] || STATE_BUCKET_EXISTS="false"
if [ "$REFUSED" = "yes" ]; then
  echo "The account refuses calls the setup needs; report the messages above. Nothing was changed." >&2
  exit 1
fi

if [ -n "$FINGERPRINT" ]; then
  echo "Transfer key:           $FINGERPRINT"
  echo "                        compare with the output of create-transfer-key.sh"
else
  echo "Transfer key:           not given"
fi
echo "Signed in as:           $CALLER"
echo "Account:                $ACCOUNT"
echo "Environment:            $ENVIRONMENT"
echo "Region:                 $REGION"
echo "Stack:                  $STACK (${STACK_STATUS:-will be created})"
[ -z "$EMPTY_STACK" ] || echo "                        the empty stack left in $EMPTY_STACK is deleted first"
# The spend limit acts on everything in the region, so show what is there.
echo "Running instances:      $INSTANCES"
echo "EKS clusters:           $CLUSTERS"
echo "Operator user:          $USER_NAME"
echo "Provisioning role:      $ROLE_NAME, assumable from ${SOURCE_CIDR:-any address}"
echo "GitHub deployment role: $PREFIX-github-deploy, for $REPOSITORY in the GitHub environment $ENVIRONMENT"
[ -z "$GITHUB_PROVIDER" ] || echo "                        the existing OIDC provider for GitHub Actions is used"
echo "Spend limit:            $BUDGET USD per month; stage 1 at $((BUDGET * 80 / 100)) USD, stage 2 at $((BUDGET * 90 / 100)) USD"
echo "Alert emails:           $ALERT_EMAIL; daily alert above $DAILY_ALERT USD"
if [ -z "$DNS_ZONE" ]; then
  echo "Hosted zone:            none"
elif [ -n "$ZONE_ID" ]; then
  echo "Hosted zone:            $DNS_ZONE, the existing zone $ZONE_ID is used"
else
  echo "Hosted zone:            $DNS_ZONE, created or kept by the stack"
fi
if [ "$STATE_BUCKET_EXISTS" = "true" ]; then
  echo "State bucket:           $STATE_BUCKET, the existing bucket is used"
else
  echo "State bucket:           $STATE_BUCKET, created or kept by the stack"
fi
[ -z "$ANOMALY_MONITOR" ] || echo "Anomaly monitor:        the existing service monitor is used"
[ "$RESUME" = "no" ] || echo "Resume:                 the provisioning role may create and change resources again"
printf "Continue? [y/N] "
read -r ANSWER
[ "$ANSWER" = "y" ] || { echo "Stopped; nothing changed."; exit 0; }

if [ -n "$EMPTY_STACK" ]; then
  echo "Removing the empty stack left in $EMPTY_STACK."
  aws cloudformation delete-stack --stack-name "$STACK"
  aws cloudformation wait stack-delete-complete --stack-name "$STACK"
fi

python3 - "$HERE/account-setup.yaml" "$HERE/spend_limit.py" "$WORK" \
  "Environment=$ENVIRONMENT" "Budget=$BUDGET" "DailyAlert=$DAILY_ALERT" "AlertEmail=$ALERT_EMAIL" \
  "SourceCidr=$SOURCE_CIDR" "DnsZone=$DNS_ZONE" "DnsZoneId=$ZONE_ID" "GitHubRepository=$REPOSITORY" \
  "GitHubProviderArn=$GITHUB_PROVIDER" "AnomalyMonitorArn=$ANOMALY_MONITOR" "StateBucketExists=$STATE_BUCKET_EXISTS" <<'PY'
import itertools, json, re, sys
template, source = (open(path).read() for path in sys.argv[1:3])
marker = "          # SPEND_LIMIT_SOURCE\n"
assert template.count(marker) == 1, "account-setup.yaml has no place for the function source"
body = "".join(("          " + line).rstrip() + "\n" for line in source.splitlines())
# CloudFormation takes 51,200 bytes without an S3 bucket. The template's
# comment and blank lines stay in the file and are not sent, and each list of
# plain values is sent on one line, which is the same YAML. Block scalars are
# sent as they are.
value = r"(?:'[^'\n,\[\]{}]*'|[\w.$/*?-](?:[^\s,\[\]{}#:]|:(?! |$))*)"
values = re.compile(r"^( *)([\w.:'-]+):\n((?:\1  - " + value + r"\n)+)(?!\1  - )", re.M)
def compact(part):
    kept, block = [], None
    for line in part.splitlines(True):
        indent = len(line) - len(line.lstrip(" "))
        if block is not None and (not line.strip() or indent > block):
            kept.append((True, line))
            continue
        block = None
        if line.strip() and not line.lstrip().startswith("#"):
            kept.append((False, line))
            if re.search(r"(?:^|: |- )[|>][0-9]?[-+]?$", line.strip()):
                block = indent
    return "".join("".join(line for _, line in group) if scalar else values.sub(
        lambda match: "%s%s: [%s]\n" % (match.group(1), match.group(2), ", ".join(
            line.split("- ", 1)[1] for line in match.group(3).splitlines())), "".join(line for _, line in group))
        for scalar, group in itertools.groupby(kept, key=lambda entry: entry[0]))
open(sys.argv[3] + "/template.yaml", "w").write(body.join(compact(part) for part in template.split(marker)))
pairs = (argument.split("=", 1) for argument in sys.argv[4:])
json.dump([{"ParameterKey": key, "ParameterValue": value} for key, value in pairs],
          open(sys.argv[3] + "/parameters.json", "w"))
PY

echo "Deploying the stack; this takes a few minutes."
if ! aws cloudformation deploy --stack-name "$STACK" --template-file "$WORK/template.yaml" \
    --parameter-overrides "file://$WORK/parameters.json" --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset; then
  echo "The stack was not deployed. Latest failures, with the resource and what was refused:" >&2
  aws cloudformation describe-stack-events --stack-name "$STACK" --max-items 60 --output text --query \
    "StackEvents[?ends_with(ResourceStatus, 'FAILED')].[LogicalResourceId, ResourceType, ResourceStatusReason]" >&2 || true
  if [ -n "$STACK_STATUS" ]; then
    echo "The update was rolled back. The previous setup, with its spend limit of ${PREVIOUS_BUDGET:-?} USD, is still in place." >&2
  else
    echo "THE SPEND LIMIT IS NOT ACTIVE." >&2
  fi
  echo "Report the messages above; the script can be run again." >&2
  exit 1
fi

# The stack sets the lifecycle of a bucket it creates. A kept bucket gets the
# same rule here; the stack's bucket policy applies to both.
if [ "$STATE_BUCKET_EXISTS" = "true" ]; then
  aws s3api put-bucket-lifecycle-configuration --bucket "$STATE_BUCKET" --lifecycle-configuration \
    '{"Rules": [{"ID": "state-versions", "Status": "Enabled", "Filter": {}, "NoncurrentVersionExpiration": {"NoncurrentDays": 90}, "Expiration": {"ExpiredObjectDeleteMarker": true}}]}'
fi

STOPPED=$(aws iam list-attached-role-policies --role-name "$ROLE_NAME" --output text \
  --query "AttachedPolicies[?PolicyName=='$STOP_POLICY'].PolicyName")
if [ -n "$STOPPED" ] && [ "$RESUME" = "yes" ]; then
  aws iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn "$STOP_ARN"
  STOPPED=""
  echo "Detached $STOP_POLICY from $ROLE_NAME. Node groups stay at zero until they are scaled up."
fi
# The spend limit also set the deploy function's reserved concurrency to zero.
# Nothing else sets one: the provisioning role is denied concurrency changes, so
# the function's OpenTofu resource does not manage a reserved concurrency.
if [ "$RESUME" = "yes" ] && [ "$(aws lambda get-function-concurrency --function-name "$PREFIX-deploy" \
    --query ReservedConcurrentExecutions --output text 2>/dev/null)" = "0" ]; then
  aws lambda delete-function-concurrency --function-name "$PREFIX-deploy"
  echo "The function $PREFIX-deploy can be invoked again."
fi

# The last lines of the run state what exists and what to do next.
finish() {
  echo
  echo "Account $ACCOUNT, environment $ENVIRONMENT, region $REGION, stack $STACK:"
  echo "  Operator user:          $USER_NAME, may only assume the provisioning role"
  echo "  Provisioning role:      $ROLE_ARN"
  echo "  GitHub deployment role: arn:aws:iam::$ACCOUNT:role/$PREFIX-github-deploy"
  echo "                          for $REPOSITORY, GitHub environment $ENVIRONMENT; invokes the function $PREFIX-deploy"
  echo "  Budget:                 $BUDGET USD per month, alerts to $ALERT_EMAIL"
  echo "  Spend limit:            stage 1 at $((BUDGET * 80 / 100)) USD, stage 2 at $((BUDGET * 90 / 100)) USD, function $PREFIX-spend-limit"
  echo "                          $ALERT_EMAIL must confirm the subscription to its reports once"
  echo "  State bucket:           $STATE_BUCKET, for the OpenTofu S3 backend with lock files"
  if [ -n "$DNS_ZONE" ]; then
    ZONE_ID=$(aws cloudformation describe-stacks --stack-name "$STACK" --output text \
      --query "Stacks[0].Outputs[?OutputKey=='ZoneId'].OutputValue")
    echo "  Hosted zone:            $DNS_ZONE ($ZONE_ID); request a delegation to these name servers:"
    aws route53 get-hosted-zone --id "$ZONE_ID" --query DelegationSet.NameServers --output text |
      tr '\t' '\n' | sed 's/^/                          /'
  fi
  if [ -n "$STOPPED" ]; then
    echo "  THE SPEND LIMIT HAS ACTED: the provisioning role can only read and remove."
    echo "  Run again with --resume or a higher --budget to lift that."
  fi
  exit 0
}

OLD_KEYS=$(aws iam list-access-keys --user-name "$USER_NAME" --query 'AccessKeyMetadata[].AccessKeyId' --output text)
if [ -n "$OLD_KEYS" ] && [ "$NEW_KEY" != "yes" ]; then
  echo
  echo "The operator already has an access key; none was created. Run again with --new-key to replace it."
  finish
fi
key_can_be_created || exit 1

# A user can have two keys. A second one is what an interrupted run leaves
# behind. A key that was never used is in nobody's hands, so it is the one to
# remove; if that does not single out one key, the choice is left to a person.
# shellcheck disable=SC2086
set -- $OLD_KEYS
if [ $# -ge 2 ]; then
  UNUSED=""
  for KEY in "$@"; do
    if [ "$(aws iam get-access-key-last-used --access-key-id "$KEY" --query AccessKeyLastUsed.LastUsedDate --output text)" = "None" ]; then
      UNUSED="$UNUSED $KEY"
    fi
  done
  # shellcheck disable=SC2086
  set -- $UNUSED
  if [ $# -ne 1 ]; then
    echo "The operator has two access keys ($OLD_KEYS) and it is not clear which one is in use." >&2
    echo "Delete the one that is not on the operator Mac, then run this script again:" >&2
    echo "  aws iam delete-access-key --user-name $USER_NAME --access-key-id KEY_ID" >&2
    exit 1
  fi
  echo "The operator has two access keys. Deleting $1, which was never used."
  aws iam delete-access-key --user-name "$USER_NAME" --access-key-id "$1"
  OLD_KEYS=$(echo " $OLD_KEYS " | tr '\t' ' ' | sed "s/ $1 / /")
fi

echo "Creating and encrypting the operator's access key for the transfer key"
echo "  $FINGERPRINT"
# The key goes from the AWS CLI through python into openssl without touching
# the disk. Python passes the credentials on and writes only the key's id to
# file descriptor 3, which is needed to delete the key if a later step fails.
CREDENTIALS='import json, os, sys
try:
    key = json.load(sys.stdin)["AccessKey"]
except ValueError:
    sys.exit(1)  # The AWS CLI printed why no key was created.
os.write(3, key["AccessKeyId"].encode())
json.dump({"type": "trove-aws-operator", "environment": sys.argv[4], "account": sys.argv[1],
           "user": key["UserName"], "role_arn": sys.argv[2], "region": sys.argv[3],
           "access_key_id": key["AccessKeyId"], "secret_access_key": key["SecretAccessKey"]}, sys.stdout)'
if ! NEW_KEY_ID=$({ aws iam create-access-key --user-name "$USER_NAME" --output json |
    python3 -c "$CREDENTIALS" "$ACCOUNT" "$ROLE_ARN" "$REGION" "$ENVIRONMENT" |
    openssl smime -encrypt -aes256 -binary -outform PEM -out "$WORK/out.pem" "$WORK/transfer-cert.pem"; } 3>&1) ||
    ! { cp "$WORK/out.pem" "$OUTPUT" && chmod 644 "$OUTPUT"; }; then
  if [ -n "$NEW_KEY_ID" ]; then
    # Without this, the next run would meet the limit of two keys per user.
    aws iam delete-access-key --user-name "$USER_NAME" --access-key-id "$NEW_KEY_ID"
    echo "The key could not be encrypted and was deleted again. The existing key is unchanged." >&2
  else
    echo "Key creation failed. An organization policy may forbid access keys, or the user already has two; report the message above." >&2
  fi
  exit 1
fi
for KEY in $OLD_KEYS; do
  aws iam delete-access-key --user-name "$USER_NAME" --access-key-id "$KEY"
done

echo
echo "Done. Send $(pwd)/$OUTPUT to the operator Mac and run there:"
echo "  ./import-credentials.sh $OUTPUT && TROVE_ENVIRONMENT=$ENVIRONMENT ./verify-credentials.sh"
echo "The unencrypted key was never written to this machine's disk."
finish
