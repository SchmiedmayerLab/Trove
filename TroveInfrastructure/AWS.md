<!--
This source file is part of the Trove open-source project
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# AWS Deployment

Trove runs on an Amazon EKS cluster in a dedicated AWS account.
The AWS overlays reuse the production Traefik routes, database and schema provisioning, Keycloak, and application TLS.
The deployment uses a public TCP Network Load Balancer (NLB), Amazon EBS for the two databases, AWS Secrets Manager for bootstrap secrets, and Amazon S3 for artifacts.
The [infrastructure configuration](terraform/aws) creates the network, cluster, identities, buckets, secret containers and hostname record that the sections below describe.
The [cluster configuration](terraform/aws-cluster) installs Argo CD and the root Application, which installs everything else in the cluster.

The [operator environment setup](#operator-environment-setup) coordinates the following deployment steps with reviewed plans.

1. An account administrator prepares the account, as described under [Account Setup](#account-setup).
2. The operator verifies the independent [certificate store](#stored-certificate), then reviews [infrastructure and credential setup](#provisioning).
3. Setup installs [Argo CD](#argo-cd-and-site-values) and stages the published [revision and image digests](#revision-and-image-digests) with consumers closed.
4. The operator reviews [certificate registration and issuance](#certificate-bootstrap) and verifies the serving pair and data authority before opening access. Promotion requires separate approval.
5. Later commits deploy from GitHub Actions, as described under [Automatic Deployment](#automatic-deployment).

## Account Setup

Each environment uses a dedicated AWS account.
An account administrator prepares it with the scripts in [`aws/account`](aws/account).
[`setup-account.sh`](aws/account/setup-account.sh) deploys the CloudFormation stack `trove-ENVIRONMENT-account-setup` from [`account-setup.yaml`](aws/account/account-setup.yaml) and inserts [`spend_limit.py`](aws/account/spend_limit.py) as the source of the spend limit function.
It refuses to run in an account other than the one named with `--account`, shows what it found and what it will change, and asks before it changes anything.
A second run updates the stack, and options that are not given keep the values of the previous run.
An account holds one environment.
Each script describes its options at the top of the file, and the template explains each guardrail next to its statement.

### Roles

Every name starts with `trove-ENVIRONMENT-`.

| Identity | Access |
| --- | --- |
| `-operator` IAM user | Can only assume the provisioning role. The setup script creates its access key outside the stack and encrypts it for the operator. |
| `-deployer` provisioning role | Provisions and operates the deployment in one-hour sessions, limited to the chosen region and the services the deployment uses. IAM, STS, Route 53, Budgets and Cost Explorer are exempt from the region limit. Roles it creates must carry the boundary. It cannot change its own permissions, the resources of the stack or the budget controls. `--source-cidr` limits the addresses it can be assumed from. |
| `-boundary` policy | Permission boundary of every role the provisioning role creates. |
| `-github-deploy` GitHub deployment role | Assumed through OpenID Connect by GitHub Actions jobs of `--github-repository` that run in the GitHub environment named like the environment. It can only invoke the function `-deploy`. |

Store the ARN of the GitHub deployment role as a secret of that GitHub environment, which keeps the account number out of public logs.
Require reviewers and restrict the GitHub environment to approved deployment refs. An unprotected environment lets workflows that name it request the deployment role.
OpenTofu creates the deploy function with the provisioning role, as described under [Automatic Deployment](#automatic-deployment).
Its resource must not set a reserved concurrency, because the spend limit uses it to block the function.

With `--dns-zone`, the stack creates a public Route 53 hosted zone of that name or uses the existing one, and the script prints its name servers for the delegation by the parent zone's administrators.
The zone is kept when the stack is deleted, so its name servers stay the same across rebuilds.
The provisioning role can change only records in it.
The stack also creates the OpenTofu state bucket `trove-ENVIRONMENT-tofu-state-ACCOUNT` for the S3 backend with lock files.
It is versioned and encrypted, blocks public access, keeps earlier states for 90 days, and is kept when the stack is deleted; a later setup uses it again.
Its bucket policy refuses connections without TLS and leaves deleting the bucket or earlier states and changing the bucket's configuration to the account administrators.
The provisioning role reads, writes and deletes state objects, also during a spend stop.

### Budget Controls

The stack creates a monthly budget for the whole account, 500 USD unless `--budget` sets another amount.
It sends email alerts at 25, 50, 80 and 100 percent of actual spend, at a forecast of 100 percent and on daily cost above `--daily-alert`, and subscribes the alert address to Cost Anomaly Detection.
The alert address is set with `--alert-email` when the script runs.

AWS has no hard spending cap.
Budgets evaluate cost data that arrives 8 to 24 hours after the usage, so each stage acts after its threshold has passed, and the month can end above the budget.
Two stages on actual spend run the function `trove-ENVIRONMENT-spend-limit` in the chosen region:

| Stage | Threshold | Action | Keeps billing |
| --- | --- | --- | --- |
| 1 | 80 percent | EKS managed node groups and Auto Scaling groups scale to zero and other running instances stop. The stop policy limits the provisioning role to reading and removing, and the deploy function's reserved concurrency is set to zero. | EKS control plane, NAT gateways, load balancers, interface endpoints, Elastic IPs, EBS volumes, buckets, secrets and the hosted zone. |
| 2 | 90 percent | Stage 1, then NAT gateways, load balancers and interface endpoints are deleted and unassociated Elastic IPs are released. | EKS control plane, EBS volumes, buckets, secrets and the hosted zone. |

Neither stage deletes clusters, volumes, snapshots, buckets, secrets or hosted zones; data on the nodes themselves is lost.
After stage 2, OpenTofu recreates the NAT gateways, endpoints and Elastic IPs with new addresses, and the AWS Load Balancer Controller recreates the load balancer once nodes run again.
After `--resume`, plan and apply `terraform/aws` without `--setup`, then `terraform/aws-cluster`, with the functions `infra` and `cluster` of the [operator shell](#operator-shell), to update the DNS record and site values to the new addresses.
The plan is accepted while the runtime is open and when it creates each missing NAT gateway, endpoint and Elastic IP with the configuration last applied. A refresh-only plan is refused, because it would only drop them from the state.
When a stage is reached early in a month, the remaining resources keep billing until the month ends; remove the deployment in that case.

Each run sends a report to the alert address once the address has confirmed its subscription.
A report marked incomplete names what is still running.
The provisioning role cannot change the budgets, the alerts or the function.

To recover, an account administrator runs `setup-account.sh` again with `--resume` or a higher `--budget`.
This detaches the stop policy and unblocks the deploy function; the operator then scales the node groups up.
Until then both stay blocked, also in the following month.
A budget notifies once per threshold: after `--resume` with an unchanged budget, stage 1 does not repeat in that month, and stage 2 still applies at 90 percent.

Scheduled work that came due while no node ran can be missing. Steps 1 and 2 apply to bounded recovery; a disposable environment schedules no backups. Once the nodes run again:

1. Check that the artifact backup has succeeded since its most recent scheduled time: 04:00 UTC today once that time has passed, otherwise 04:00 UTC yesterday.

   ```sh
   kubectl get cronjob -n trove trove-artifact-backup \
     -o jsonpath='{.status.lastSuccessfulTime}{"\n"}{.status.active}{"\n"}'
   ```

   The first line is the completion time of the last successful scheduled run and is empty before the first one. If it is that time or later, the copy is complete. Otherwise, if the second line names a running Job, wait for it and check again. If no Job runs, that day's copy is missing. Run the job `artifact-backup-manual` as under [Backups](#backups). Check the Job itself: `kubectl get job -n trove artifact-backup-manual -o jsonpath='{.status.succeeded}'` prints `1` once the copy has succeeded. Read its log, then delete the Job.
2. Check with `kubectl get backup -n trove` that `trove-db` and `keycloak-db` each have a completed backup since their last scheduled time, 03:00 and 03:15 UTC. If one is missing and none is running, create a `Backup` for that cluster as under [Backups](#backups).
3. Delete the failed Jobs of `trove-certificate-publisher` whose pods never started. They [stop a reset](#development-database-reset), and the next run every two minutes replaces them.
4. Wait until all Applications are Healthy. The hourly artifact cleanup makes up for missed runs with its next one.

An administrator can start either stage by hand.
With `"dry_run": true` the function only logs what it would do:

```sh
aws lambda invoke --region REGION --function-name trove-ENVIRONMENT-spend-limit \
  --cli-binary-format raw-in-base64-out --payload '{"stage": 2, "dry_run": true}' /dev/stdout
```

A real run uses `{"stage": 1}` or `{"stage": 2}` with `--invocation-type Event`, so the AWS CLI does not wait for the run and retry it.

### First Use

1. On the operator Mac, run `./create-transfer-key.sh FILE` from `TroveInfrastructure/aws/account`.
   It creates the transfer key in the login Keychain as `trove-aws-transfer-key`, writes its certificate to `FILE` and prints the key's fingerprint.
   Choose a `FILE` outside the repository and hand it to the administrator; it holds no secret.
2. The administrator runs the setup with bash, AWS CLI version 2, openssl and python3, either from `TroveInfrastructure/aws/account` after `aws login`, or in AWS CloudShell after uploading `setup-account.sh`, `account-setup.yaml`, `spend_limit.py` and the certificate file into one directory:

   ```sh
   bash setup-account.sh --account ACCOUNT --environment ENVIRONMENT \
     --alert-email ADDRESS --dns-zone ZONE --transfer-certificate FILE
   ```

   Compare the fingerprint in the summary with the operator's before answering `y`.
   Calls or resources that the account's organization refuses are printed, and nothing usable is created in that case.
   The run writes `trove-ENVIRONMENT-aws-credentials.pem`, which only the transfer key can decrypt; send it to the operator.
   Request the delegation to the printed name servers and confirm the subscription email at the alert address.
3. In the same administrator session, verify the account setup after confirming the subscription:

   ```sh
   bash setup-account.sh --verify --account ACCOUNT --environment ENVIRONMENT \
     --region REGION --budget MONTHLY_USD --daily-alert DAILY_USD \
     --alert-email ADDRESS --dns-zone ZONE --github-repository OWNER/REPOSITORY
   ```

   Include `--source-cidr CIDR` when access is restricted, or `--source-cidr ''` to verify that there is no source-address restriction. Pass `--dns-zone ''` to verify that no zone was configured.
   Pass the intended setup values to check them against the stack. Omitted configuration options use the existing stack parameters.
   AWS CLI history must be disabled or unset in the active profile. The command checks this before account reads because the CLI can record API responses before applying output filters.
   The command reads the stack, IAM trust and policy attachments, operator and GitHub inline policies, and state bucket protections. It checks the identity and available default version of the spend-stop policy even when the policy is detached.
   It also verifies the fixed account-wide budgets, their active periods, cost inclusion and percentage notifications, the SNS policies and confirmed subscriptions, the Lambda invocation permissions, stage configuration and nonzero reserved concurrency when configured, and the confirmed cost anomaly subscriber. It reports whether the spend-stop policy is attached and exits with an error if a checked value differs, a response is ambiguous, or a read fails.
   It needs no transfer certificate, does not create or replace credentials, and makes no changes in AWS. Run it again after account setup updates or when checking an existing environment.
   This readback checks the listed configuration, including the ARNs of the attached managed policies. Managed policy contents, effective authorization under IAM and organization policies, DNS delegation, actual notification delivery, and execution and recovery of the spend stages require separate verification.
4. On the operator Mac, `./import-credentials.sh trove-ENVIRONMENT-aws-credentials.pem` stores the access key in the Keychain as `trove-ENVIRONMENT-aws-operator-key`.
   `TROVE_ENVIRONMENT=ENVIRONMENT ./verify-credentials.sh` assumes the provisioning role, reads the account and confirms that two calls are refused.
5. The administrator rehearses the spend limit with the dry run.
   A real stage 1 while nothing is deployed, lifted with `--resume`, confirms the function's permissions and the report email.

`--new-key` replaces the operator's access key and needs the transfer certificate again.

### Operator Access

[`aws-operator.sh`](aws/account/aws-operator.sh) runs one command with one-hour credentials of the provisioning role in its environment.
It ignores the caller's AWS configuration, credentials files and `AWS_` variables except `AWS_CA_BUNDLE`.
[`tofu-operator.sh`](aws/account/tofu-operator.sh) and [`kubectl-operator.sh`](aws/account/kubectl-operator.sh) run OpenTofu, kubectl or Helm through it, for example `./tofu-operator.sh DIRECTORY --setup plan -out=deployment.tfplan` or `./kubectl-operator.sh KUBECONFIG kubectl get nodes`. The AWS infrastructure operator validates each saved plan when planning and again before applying it. It creates a private `PLAN.trove-receipt` alongside the plan, binding the plan bytes to the checkout, configuration, provisioning account, role and region, initialized backend and workspace, planning mode and variable inputs. Keep both files at their original paths until apply, together with the original variable files and environment inputs. Preserve the exact deployment Lambda ZIP generated during planning at `.terraform/deploy-function.zip` when the runtime is enabled. The operator checks its bytes against the saved plan’s source code hash before apply. The private `.trove-plan-ledger/` directory in each AWS configuration records issuance and consumption independently of the sidecar. Apply records consumption before running OpenTofu, so a failed apply requires a new reviewed plan and restoring a sidecar cannot replay a consumed receipt.
The operator scripts use the environment `dev` unless `TROVE_ENVIRONMENT` names another one.
Environment setup takes its explicit account, region and environment from the reviewed descriptor. It sets `TROVE_ENVIRONMENT` for the wrapper and verifies the session against the descriptor before accessing the deployment.
For separate certificate bootstrap or verification, set `TROVE_ENVIRONMENT` explicitly and pass the independently reviewed environment as `--environment`, even for `dev`.

The environment setup command invokes the same infrastructure plan verifier as `tofu-operator.sh DIRECTORY --setup` inside the provisioning session. The setup validator permits creation and in-place updates only, refuses a fenced or disabled runtime, and rejects removal, replacement, import or recreation of missing resources. Outside setup, an ordinary plan recreates only what the second [budget stage](#budget-controls) deleted. Every plan is limited to the known resource inventory, and must result in blocked public access and the expected encryption for both persistent buckets and in versioning of the backup bucket. [Persistent Environment Resources](#persistent-environment-resources) lists the changes of persistent resources that a plan may contain. Existing infrastructure with missing lifecycle flags requires separate validated reconciliation. A refresh-only setup step also uses a reviewed saved plan, with `-refresh-only` on the planning command. Change an applied recovery policy separately, using `--policy-change --desired-policy '{"mode":"bounded","window_days":14}' plan -out=PLAN` and, after approval, the same desired policy with `apply PLAN`. The explicit policy must match the plan and its receipt. Refresh and runtime rebuild plans must preserve the applied policy.

### Limits

- IAM cannot restrict the instance types of an EKS managed node group, or spot capacity that a node group or Auto Scaling group launches. The account's service quotas and the spend limit bound them.
- IAM cannot restrict the trust policy of a role. The provisioning role can create a role that another principal may assume; the boundary limits what that role can do.
- The stop binds the provisioning role. Roles it created carry the boundary and are not stopped.
- The provisioning role can start Session Manager port forwarding to instances in the region. Such a session can reach instance metadata and the credentials of instance roles.
- A cluster autoscaler that still runs can scale a node group up again within its maximum.
- After a stage, controllers in the cluster no longer run. Finalizers of load balancer Services and volume claims cannot complete, so an approved environment retirement may need the node groups scaled up first, which needs `--resume`.

### Account Removal

1. Complete the separately approved environment retirement described under [Deployment Removal](#deployment-removal), including a separate decision on the retained certificate. The account setup does not own the runtime resources and roles.
2. The administrator detaches the stop policy if the spend limit acted, deletes the operator's access keys and deletes the stack:

   ```sh
   aws iam detach-role-policy --role-name trove-ENVIRONMENT-deployer \
     --policy-arn arn:aws:iam::ACCOUNT:policy/trove-ENVIRONMENT-spend-stop
   aws iam list-access-keys --user-name trove-ENVIRONMENT-operator
   aws iam delete-access-key --user-name trove-ENVIRONMENT-operator --access-key-id KEY_ID
   aws cloudformation delete-stack --region REGION --stack-name trove-ENVIRONMENT-account-setup
   ```

   The hosted zone and the state bucket stay, and a later setup in the account uses them again.
   The bucket policy is deleted with the stack, so the kept bucket has none until the next setup run.
   To remove the bucket, the administrator deletes every object version and delete marker, for example in the S3 console with Empty, and then deletes the bucket:

   ```sh
   aws s3api delete-bucket --region REGION --bucket trove-ENVIRONMENT-tofu-state-ACCOUNT
   ```

3. On the operator Mac, delete the operator's access key, and the transfer key once no environment needs it:

   ```sh
   security delete-generic-password -a trove-aws -s trove-ENVIRONMENT-aws-operator-key
   security delete-generic-password -a trove-aws -s trove-aws-transfer-key
   ```

## Operator Environment Setup

The [environment setup command](tools/setup_aws_environment.py) uses one local
JSON descriptor and the provisioning role for each environment. First complete
[Account Setup](#account-setup), including the administrator's CloudFormation
setup, credential transfer, DNS delegation and budget subscription. Obtain the
institution's OIDC registration, provider credentials and directory access
where applicable. Create and protect the corresponding GitHub environment, or
plan its initial protection through the optional GitHub setup stage below. These administrator
and institutional actions have separate approvals.

Keep the descriptor and candidate evidence outside the repository, in a
private site directory. Use a clean, dedicated checkout at the reviewed
configuration commit. The descriptor has the following form (replace the example
values with the reviewed site values).

```json
{
  "schema_version": 1,
  "account": "ACCOUNT",
  "environment": "dev",
  "region": "REGION",
  "hosted_zone_id": "ZONE_ID",
  "dns_zone": "example.edu",
  "hostname": "dev.example.edu",
  "github_repository": "OWNER/REPOSITORY",
  "api_access": "development",
  "api_allowed_cidrs": ["192.0.2.1/32"],
  "configuration_revision": "REVIEWED_CONFIGURATION_COMMIT",
  "candidate": "candidate.json",
  "candidate_sha256": "REVIEWED_CANDIDATE_FILE_SHA256",
  "credential_mode": "initialize",
  "runtime_lifecycle": {
    "runtime_enabled": true,
    "runtime_access_fenced": false
  },
  "recovery_policy": {"mode": "bounded", "window_days": 14},
  "custody_evidence": {"path": "custody.json", "sha256": "REVIEWED_SHA256"},
  "certificate": {
    "store_arn": "EXACT_INDEPENDENT_CERTIFICATE_STORE_ARN",
    "generation": "REVIEWED_GENERATION",
    "source": "first-use",
    "trust_roots": {"path": "roots.pem", "sha256": "REVIEWED_SHA256"},
    "first_use_job": "REVIEWED_JOB_NAME"
  },
  "cost": {
    "daily_usd": 10.50,
    "monthly_usd": 320,
    "monthly_budget_usd": 500,
    "basis": "Reviewed regional prices, sizing, expected usage and retained storage"
  },
  "site": {
    "overlay": "aws-dev",
    "staging_certificate": false,
    "identity_provider": null,
    "archive_generation": "NEW_LOWERCASE_UUID"
  },
  "external_credentials": {
    "sources": {}
  }
}
```

Use the published candidate artifact from the reviewed publication run. Record
its SHA-256 from that artifact independently of the descriptor. The command
validates the publication run identity, the four image repositories and index
and platform digests, and the validator manifest identity against the candidate
commit in the local Git checkout. Publication review and artifact acquisition
take place before this command. Configure the nonsecret site settings in
`site` as described under [Argo CD and Site Values](#argo-cd-and-site-values),
[Archive Generations](#archive-generations),
[Identity Provider](#identity-provider), [Inference Provider](#inference-provider)
and [Directory Lookup](#directory-lookup). For environments other than `dev`,
the descriptor requires institutional SSO and the `production` API access
setting with an empty CIDR list. Trusted setup uses the production issuer;
TLS rehearsal uses its separate approved procedure. Supply both runtime lifecycle
flags and recovery policy explicitly and use their previously applied values when adopting or refreshing
an environment. The setup receipt verifier refuses a runtime lifecycle transition;
review such transitions through the runtime lifecycle procedure. Ordinary setup
requires `runtime_enabled: true` and `runtime_access_fenced: false`. An applied
access fence stops setup, including activation and deployment, until the separately
reviewed recovery procedure permits the next operation.

The certificate store is independently managed. Before planning infrastructure,
obtain its exact ARN from the reviewed store registration. Only for an independently
authorized first issuance, run the following from `TroveInfrastructure` with the
reviewed `ENVIRONMENT`, `ACCOUNT`, `REGION` and `TROVE_HOSTNAME`. Review the plan and use its
`plan_sha256` as `APPROVAL` for the separately approved apply.

```bash
store=(--environment "${ENVIRONMENT:?}" --account "${ACCOUNT:?}" --region "${REGION:?}"
       --hostname "${TROVE_HOSTNAME:?}" --create-store --first-use)
TROVE_ENVIRONMENT="$ENVIRONMENT" ./aws/account/aws-operator.sh \
  python3 tools/bootstrap_aws_certificate.py plan "${store[@]}"
# After approval of that exact plan
TROVE_ENVIRONMENT="$ENVIRONMENT" ./aws/account/aws-operator.sh \
  python3 tools/bootstrap_aws_certificate.py apply "${store[@]}" --approve "${APPROVAL:?}"
```

Record the returned `arn` in `certificate.store_arn`. A missing or changed store
on an existing site requires recovery. Never repeat creation to recover a certificate.

For a retained certificate, set `certificate.source` to `retained` and record
`current_version`, `leaf_sha256` and the approved trust roots. Verify the retained
pair using the certificate verifier. A legacy serving target additionally needs
the independently recorded `legacy_cluster_uid` and `legacy_serving_secret_uid`.
Both must match the live target before registration, including on resume. An unregistered retained store
may need the `retained_authorization` evidence reference required by the
bootstrap helper. That authorization must pin the immutable `publisher_role_id` from infrastructure outputs. For first use, record a unique `first_use_job` name. After that
Job completes successfully, independently record `current_version`,
`leaf_sha256`, `first_use_job_uid`, `server_platform_record` (path and SHA-256),
and optionally `server_runtime_manifest` (path and SHA-256). These pin the original
publication's Linux/amd64 server manifest and runtime image evidence for confirmation.

For identity custody use `credential_mode: "initialize"` only for verified
genuinely fresh identity custody. Use `adopt` for retained keys and data; both
restored keyrings must match their independently authorized ARNs and current
versions. Certificate first use and identity custody are independent decisions.

### Reviewed Authority Records

The custody record contains these nonsecret fields, with the exact descriptor
site values for `account`, `environment`, `region` and `hostname`.

```json
{
  "schema_version": 1,
  "account": "ACCOUNT",
  "environment": "dev",
  "region": "REGION",
  "hostname": "dev.example.edu",
  "credential_mode": "initialize",
  "authorization": "initialize-fresh-environment",
  "keyrings": {
    "source-identity-keyring": null,
    "inference-keyring": null
  },
  "proof": {"path": "identity-custody-proof.json", "sha256": "REVIEWED_SHA256"}
}
```

For `adopt`, use `authorization: "adopt-retained-identity"` and change each
keyring entry to an object with its exact `arn` and `version`.

The referenced proof is a separate JSON object with exactly
`schema_version: 1`, the four site fields, `credential_mode` and `keyrings`.
For each keyring it records the exact `arn`, `current` version ID and `versions`
map from version ID to sorted stage labels, including deprecated versions.
For initialization, capture both empty containers after infrastructure provisioning
and before approving `credentials`. Each proof entry has `current: null` and
`versions: {}`. Preserve this original snapshot across retries. Replan after
updating the descriptor or its evidence.

The [runtime observer](tools/check_aws_environment_runtime.py) checks the proof
against live keyring history and the local ledger. Consumer
activation and deployment require the reviewed activation record described below.

Before consumer activation add the descriptor's `activation_evidence` reference
(path and SHA-256). The record has `schema_version: 1`, the same four site fields,
`authorization: "activate-consumers"`, `candidate_sha256`,
`custody_evidence_sha256`, the site's `archive_generation`, and two objects:

- `certificate` has the exact `arn`, `generation`, `version`, `leaf_sha256`,
  `cluster_uid` and `serving_secret_uid`.
- `data_authority` has `mode` and `proof`, the path and SHA-256 of the record
  `data-authority.json` that
  [`recover_aws_environment.py verify`](tools/recover_aws_environment.py) writes.

`verify` writes the mode `fresh-empty` before the first activation, when both
databases and the artifact bucket are empty, and `retained-restored` after a
[reset](#development-database-reset) or a [restore](#replacing-a-cluster).
Retained custody accepts only `retained-restored`. The record names the site, the
archive generation, the reconcile result and, for `trove-db` and `keycloak-db`,
the UID of the Cluster, the PostgreSQL system identifier and the archive and
[position](#end-of-a-recovery) that it was recovered to. The observer compares the generation, UIDs and system
identifiers with the live databases, so a database that was lost and created
again needs a new record. With disposable recovery the generation is `null`, the
mode is `fresh-empty`, and the databases are compared only at the first activation.

The optional `database_evidence` reference is required before the first `cluster`
stage of a closed site without activation evidence. It names the record that
`verify` wrote for the archive generation or, after a reset, the inventory record
of the reset. A site with `recovery_bootstrap` needs none.

All evidence paths are relative to the descriptor directory or absolute paths
outside the repository. The original publication candidate, trust roots and
authority proof files remain pinned by SHA-256. An activation record is issued
only after the serving pair, identity custody and data authority are verified.

The external credential references name Keychain items by service and account,
for example `"sources": {"identity": {"service": "SERVICE", "account": "ACCOUNT_NAME"}}`.
Use the same form for `inference` and `directory`. Alternatively, provide
`"retained_identity_arn": "EXACT_ARN"` inside `external_credentials` for the
site's retained identity provider client secret. Select one identity source.
The descriptor holds only references and public configuration. Values stay in
Keychain or Secrets Manager. A source may be omitted while registration is
pending; cluster activation requires a verified source for every configured
external provider.

Run `python3 tools/setup_aws_environment.py "$SITE" oidc` locally to print the
institutional OIDC registration values. The command derives the callback
`https://HOSTNAME/auth/realms/trove-researchers/broker/ALIAS/endpoint` from the
reviewed site and provider alias, and lists the issuer, scopes and endpoints.
For an independently acquired discovery document, optionally add
`"oidc_discovery": {"path": "discovery.json", "sha256": "REVIEWED_FILE_SHA256"}`.
The command checks the exact issuer, authorization, token, JWKS and user-info
endpoints against that local evidence. It makes no discovery request.
Institutional registration, redirect changes, credential issue and directory
access remain subject to the institution's approval.

Review the [cost estimate](#cost-estimate) for the selected region and sizing,
including retained resources, usage and the private API setting. Record the
reviewed daily and monthly estimates and the administrator's monthly budget.
The command displays these estimates when planning. Verify them against the
actual account budget and charges before approving an apply.

### Planning and Applying

From `TroveInfrastructure`, set `SITE` to the path of the external descriptor.
For interactive setup, run:

```sh
python3 tools/setup_aws_environment.py "$SITE" run
```

The command plans each stage, displays the site, account, hostname and custody mode,
and identifies its review record. For each mutation it displays the exact approval hash. Enter that hash to approve the mutation. Each plan and
apply obtains a new provisioning-role session. A declined approval or missing
prerequisite stops the sequence, and so does a `cluster` stage without
activation evidence. After resolving the prerequisite, use
`run --from-stage STAGE` to resume with a fresh plan. Individual commands remain
available:

```sh
python3 tools/setup_aws_environment.py "$SITE" plan infrastructure
python3 tools/setup_aws_environment.py "$SITE" apply infrastructure --record RECORD --approve SHA256
```

The command enters the matching isolated provisioning role, checks the account,
region, role policies, DNS delegation and the retained state bucket's ownership,
region, encryption, versioning and public access block. It initializes separate
S3 backends with lock files at `aws/terraform.tfstate` and
`aws-cluster/terraform.tfstate`. The parent's private `trove-ENVIRONMENT-operator`
directory holds the backend metadata, isolated kubeconfig and individual plan
records. Protect these local records as sensitive infrastructure state.

Each plan writes `review.txt`. Every stage that supports apply also prints an approval hash. Review the complete plan
and cost assumptions. An apply requires the exact hash for that stage and
record. It checks the same descriptor, candidate, configuration revision,
S3 state object versions, applicable infrastructure outputs, cluster identity
and credential version history before mutation. Approval binds each saved
OpenTofu plan to its single-use operator receipt. Cluster verification checks
the allowed resources and current infrastructure state even when bootstrap
targets only the Argo CD release and initial revision. Infrastructure plans preserve
the Lambda ZIP in the review record, verify it against the planned source
hash and restore the reviewed archive immediately before apply. Cluster plans
must preserve the existing root Application's deployment-owned source,
revision and annotations, including the verified image digests. The initial
root bootstrap uses the reviewed revision without deployment annotations.

The local operator ledger at `~/.trove-operator/ACCOUNT-ENVIRONMENT` binds each
approval to a unique record and records consumption before any mutation.
The ledger and checkout locks serialize operator commands on this machine
across descriptor directories and checkouts. Keep that private ledger when
moving the site files. Coordinate changes with any other operator or machine.
Deletes, replacements, state moves, imports and unexpected Argo CD source
changes are refused. The activation marker retains its indexed state and updates only its reviewed inputs. Replan after
changed evidence or a completed stage, and after a failed apply of every stage except `certificate-registration`,
`certificate-issuance` and `cluster`.

After an apply, the command repeats its live check for up to 20 minutes until Argo CD, the rollouts, the load balancer
and the certificate publisher have settled, and prints the current reason. The wait ends early when Argo CD has given up
the sync of an Application. The command then names the Application, the failed resources and, for the operator Job and
the realm import, the failed containers with the last lines of their logs. It shows no log of another container, only
the error lines of the realm import. It leaves out YAML and JSON that name a credential, says so, and replaces other
values that look like credentials and email addresses with `[redacted]`. This matches patterns, so review the output before sharing it. While Argo CD still retries, the failure is
reported and the wait continues.

If an apply of `argocd`, `cluster-closed`, `candidate-staging`, `certificate-issuance` or `cluster` ends without
`apply-completed`, correct the reported cause and repeat the same `apply` command with its record and approval. When the
output said that the change is applied, the command starts each sync that Argo CD gave up again, waits, and completes
the stage without another OpenTofu run. It starts the sync of an Application only when its source, destination, project
and sync policy are those that the applied root Application renders, which it checks with `kubectl kustomize`. It refuses if the descriptor, candidate, configuration revision, state, cluster,
deployment credentials or root Application changed since the apply, and if a sync was given up while automated sync is
off. With the private API setting, the repeated command needs an open `connect` session, as described below. After such
a refusal and for every other stage, plan and apply the stage again. A new plan also refuses a sync that was given up,
so start that sync first, for example with `argocd app sync NAME`. A submitted first-use Job
is not repeated; continue with `certificate-ready`. The wait fits into the one-hour session that each plan and apply
obtains. With the private API setting, an interactive `run` keeps its connection open in one further session for all
stages; when a long run outlasts it, end the run and resume with `run --from-stage STAGE`.

Repeat an interrupted `apply` of `certificate-registration` with its record and approval as well. It ends the
[controller pause](#controller-pause) and completes the stage if the registration was confirmed. Otherwise it registers
nothing and asks for a new plan. If the registration is confirmed but its lock remains, the command says so; remove the lock as
under [Registration Lock](#registration-lock) and repeat it. It starts nothing if the site has reached a later stage or the
state, cluster or root Application changed since the approval.

OpenTofu applies the new site values before it changes the root Application. When an apply of `certificate-issuance` or
`cluster` ends in between, the root still shows the earlier values. The repeated command then plans what is left, applies
it only if every change belongs to the approved ones, and completes the stage. A killed OpenTofu process can also leave a
state that shows neither change, although the cluster has accepted the root. The repeated command then continues only when
the live root is exactly the approved one and the state shows recorded values. When nothing is left, it applies nothing. For this comparison the operator directory
keeps the site values of the last applies in `earlier-site-values.json`. Without that file such a plan is refused. An
approval is refused when another setup stage or the reset has applied the cluster since. This check does not see an apply
that was made directly through [`tofu-operator.sh`](aws/account/tofu-operator.sh). Until the
interrupted `cluster` stage that opens public access has completed, the opening can only be finished, and closing the site
comes after it.

A failed OpenTofu run reports its error without source excerpts. An interrupted one can leave its state lock, and the next
run then names the identifier of the lock. Confirm that no other operation runs, and remove exactly that lock in the
[operator shell](#operator-shell), with `aws` or `aws-cluster` as `ROOT`. No command removes a lock by itself.

```sh
TF_DATA_DIR="$OPERATOR_DIR/data-ROOT" ./aws-operator.sh tofu -chdir=../../terraform/ROOT force-unlock LOCK_ID
```

Generated credential plans bind exact container ARNs, account and environment
tags, complete version history and the missing set. Initialization uses an
idempotent request token and isolated staging label, confirms the current
version, and never moves a concurrently established value. A historical
version without a current version requires explicit recovery. The local ledger
reserves each keyring immediately before generating it, records `write-started`
before sending its first write, and confirms the exact current token afterward.
An interruption before any keyring is reserved permits a normal fresh plan.
A reservation without a first-write marker can resume only if the same container
is still genuinely empty, the custody check passes, and a new plan is approved.
Once the first-write marker exists, inspect the exact recorded ARN and
deterministic version token with DescribeSecret and ListSecretVersionIds
(including deprecated versions). If the recorded token is current and the
setup stage label is gone, a fresh reviewed plan can confirm and adopt it.
A staged, missing or different version requires separately reviewed recovery and
identity-custody verification before changing any stage labels. Keep the ledger
markers. Never generate a replacement for a potentially written keyring.
Completed keyrings are preserved or verified against retained custody.

| Stage | Operation |
| --- | --- |
| `infrastructure` | Plans the AWS infrastructure, then applies the reviewed plan. |
| `refresh` | Plans and applies refresh-only to record the endpoint addresses and what AWS reports for the new resources. |
| `credentials` | Keeps existing values and initializes only approved empty containers after independent certificate store registration and verified fresh or retained identity custody. |
| `external-credentials` | The [standalone command](tools/sync_aws_external_credentials.py) only compares values. Use this setup stage to check complete version history and approve initialization of empty or verified staged credentials. Skip this stage if no external providers are configured. |
| `argocd` | Installs the Argo CD Helm release and establishes the reviewed initial revision in its immutable Terraform data resource. |
| `cluster-closed` | Creates or reconciles the root with certificate generation and candidate unset and serving readiness false. Only the closed infrastructure and suspended publisher may synchronize. |
| `candidate-staging` | Selects the reviewed immutable candidate for the closed root and verifies the candidate before the certificate steps. |
| `certificate-registration` | Plans and applies the independent bootstrap helper, registering an explicitly empty first-use target or seeding the verified retained pair. The apply [pauses the controllers](#controller-pause) for the registration and starts them again. |
| `certificate-issuance` | Applies the exact registered generation and immutable candidate, with serving readiness false. |
| `certificate-first-use` | For fresh certificate issuance only, prepares the verified suspended publisher's explicit first-use Job and submits that exact manifest after approval. Its UID is recorded. Complete typed live Job and Pod inventories are re-read just before submission; a continuation token or existing publication attempt stops the action. |
| `certificate-ready` | For first use only, verifies the completed Job and publication image evidence, current version and fingerprint, then applies the independent ready registration transition. |
| `cluster` | Requires verified TLS and completed custody and applies the same generation and candidate with serving readiness true. Without `activation_evidence` it starts Keycloak and the server configuration, holds the server at zero replicas and opens no public route. With the evidence, and after its live checks, it starts the server and opens public access. With bounded recovery the first run has no evidence, because the [databases are reconciled and verified](#archive-generations) between the two. |
| `github` | Uses [GitHub environment setup](tools/configure_aws_github.py) to check role trust and existing protection, and separately approve reconciling the role secret and two site variables. |
| `github-initial-setup` | Alternative to `github` when the descriptor includes `github_protection`. Plans creation of a protected environment or addition of missing approved deployment refs, together with its role secret and site variables. |
| `deployment` | Reads the current root revision and records the exact candidate patch for separate promotion. This stage accepts only `plan`. |

For the private API setting, interactive setup asks for approval to open the
temporary Session Manager session before `refresh` and closes it on exit.
For individual stages that need the private API, including `refresh`, use
`python3 tools/setup_aws_environment.py "$SITE" connect` in a second terminal.
The command initializes the state backends, checks the exact cluster, refuses
an occupied loopback port, and writes its own kubeconfig with the original EKS
TLS server name. It confirms the API is ready and explicitly terminates the
session by its ID on exit. End a foreground connection with Ctrl-C. An
unconfirmed session termination stops setup for operator recovery. Install the
Session Manager plugin as described under [Kubernetes API Access](#kubernetes-api-access).

The GitHub stage checks the existing protected environment and can be planned
separately from the Terraform stages. Its apply sets only the environment's
`AWS_DEPLOY_ROLE_ARN`, `AWS_REGION` and `TROVE_HOSTNAME`. GitHub does not
expose a stored secret's value, so presence alone cannot confirm the role ARN.
To include initial creation or missing deployment refs in the approval, set the
optional `github_protection` descriptor field to the agreed policy, for example:

```json
{
  "reviewers": ["REVIEWER_LOGIN"],
  "deployment_refs": [["branch", "main"]]
}
```

The refs of `staging` and `production` are release tags, as described under [Automatic Deployment](#automatic-deployment).

With that field, use `plan github-initial-setup` followed by its own approved
`apply github-initial-setup`. The record contains the exact reviewers, refs,
role secret and site variables. The helper reuses matching protection, adds
only missing approved refs and refuses divergent existing policy. The ordinary
`github` stage accepts descriptors without this field and leaves protection
unchanged. The repository-wide deployment variable requires a separate
administrator action.

### Operator Shell

The setup and reset commands set their own environment. Every other command on this page that uses `infra`, `cluster`, `output`, `kubectl`, `aws` or `recover` runs in a shell prepared as follows, for each environment. The setup command initializes each OpenTofu root in its own data directory below the operator directory, outside `terraform/aws/.terraform`. The tools read the infrastructure backend from `TF_DATA_DIR`, so the variable is exported.

Start in `TroveInfrastructure/aws/account` of the dedicated checkout. Set `SITE` to the absolute path of the [descriptor](#operator-environment-setup).

```bash
export TROVE_ENVIRONMENT="$(jq -er .environment "${SITE:?}")"
export OPERATOR_DIR="$(cd "$(dirname "$SITE")" && pwd -P)/trove-$TROVE_ENVIRONMENT-operator"
export KUBECONFIG="$OPERATOR_DIR/kubeconfig.json"
export TF_DATA_DIR="$OPERATOR_DIR/data-aws" TF_WORKSPACE=default
ACCOUNT="$(jq -er .account "$SITE")" REGION="$(jq -er .region "$SITE")" TROVE_HOSTNAME="$(jq -er .hostname "$SITE")"

kubectl() { ./kubectl-operator.sh "$KUBECONFIG" kubectl "$@"; }
aws() { ./aws-operator.sh aws "$@"; }
infra() { ./tofu-operator.sh ../../terraform/aws "$@"; }
output() { infra output "$@"; }
cluster() {
  TF_DATA_DIR="$OPERATOR_DIR/data-aws-cluster" ./tofu-operator.sh ../../terraform/aws-cluster \
    --infrastructure-data-dir "$OPERATOR_DIR/data-aws" "$@"
}
recover() {
  ./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/recover_aws_environment.py \
    --environment "$TROVE_ENVIRONMENT" --records "${RECORDS:?}" "$@"
}
```

`output -raw hostname` must print the hostname of the descriptor. `cluster` accepts only `plan` and `apply`.

A new checkout has no provider files. The setup command initializes both roots itself, but it refuses a fenced or disabled runtime. Initialize them by hand in that case, or after the operator directory was lost:

```bash
mkdir -p ../../terraform/aws/.terraform
for root in aws aws-cluster; do
  TF_DATA_DIR="$OPERATOR_DIR/data-$root" ./tofu-operator.sh "../../terraform/$root" init -lockfile=readonly \
    -backend-config="bucket=trove-$TROVE_ENVIRONMENT-tofu-state-$ACCOUNT" -backend-config="key=$root/terraform.tfstate" \
    -backend-config="region=$REGION" -backend-config=encrypt=true -backend-config=use_lockfile=true
done
```

### TLS Registration and Runtime Fencing

Infrastructure and refresh both use the
`tools/verify_aws_runtime_plan.py --mode setup --operator plan|apply` interface
inside the already authenticated provisioning session, with the exact isolated
backend directory, generated variable file and saved plan. Its independent
receipt and the environment setup approval must both pass. A refresh-only plan
must keep the previously applied runtime lifecycle flags. Infrastructure plans
cannot make a lifecycle transition in ordinary setup.

The runtime observer at
`tools/check_aws_environment_runtime.py` accepts
`--descriptor FILE --stage STAGE --phase prepare|verify|archive`, plus `--kubeconfig FILE`
for `argocd`, the closed cluster and certificate stages, `cluster` and `deployment`.
Setup passes `--first-use-job-uid UID` only when verifying the submitted
first-use Job. For an interrupted bootstrap it passes `--resume-intent INTENT`
during preparation to verify the exact pending transition. The observer is read-only. It checks actual
live state and returns a single JSON object with `schema_version: 2`, the exact
`account`, `environment`, `region`, `hostname`, `stage`, `phase`,
`candidate_sha256`, and an `evidence` object. The common evidence fields are:

| Field | Value |
| --- | --- |
| `states` | Exact S3 latest object identity for `aws` and `aws-cluster`, each null or `{version, etag}`. |
| `runtime_lifecycle` | Applied `runtime_enabled` and `runtime_access_fenced` booleans. Null only before initial infrastructure provisioning, with independent verification that no previously applied lifecycle exists. |
| `certificate` | The independent store `arn`, exact registration `tags`, complete `versions` map of version IDs to sorted stage labels, and `current` version or null. |

For `credentials`, all closed cluster/certificate stages, `cluster` and
`deployment`, also return `custody_evidence_sha256`. For `deployment`, and for
`cluster` with activation evidence, also return `activation_evidence_sha256`. Every Kubernetes stage
returns the live `cluster_uid` and `consumer_gate` (`closed`, `internal` or `ready`),
and every Kubernetes stage after `argocd` returns `root_uid` (null only before
initial closed-root creation). With bounded recovery, `cluster` and `deployment` also
return `barman_sha256`, the digest of the archive configuration and identity of both
databases. The setup command compares these concrete
observations with independent state, live UIDs and reviewed evidence. Prepare
evidence is bound to the stage approval and rechecked immediately before apply.

The `archive` phase exists only for the `cluster` stage with bounded recovery and
requires `--kubeconfig FILE`. It runs only the inspection of both Barman archives
that `cluster` and `deployment` include, and its `evidence` has the single field
`barman_sha256`. Setup runs it before it finishes an interrupted activation apply.

For ready consumers and completed first-use publication, the observer reads
public GHCR artifacts anonymously by digest. Each repository requires the combined
index, both platform indexes and both runtime manifest and config pairs. Each
document is limited to 4 MiB. Both Linux image configs must carry the reviewed
source revision. The operator needs read access to Nodes and ReplicaSets through
the existing cluster session.

The observer checks every selected server, extractor, web and validator container
and the completed trust initializer against the pinned index, or the manifest or
config for its Node.
It checks the completed first-use publisher on Linux/amd64 against the same
evidence and the independent platform record. A publisher reporting a config
digest also requires the reviewed `server_runtime_manifest`. If a selected Pod,
controller, Node identity or platform changes during verification, repeat the
observation after the rollout settles. Image verification grants no activation
authority.

The observer checks the following predicates against real state. A verified
stored certificate or explicitly permitted empty first-use history is sufficient
before private issuance; neither requires serving TLS.

| Stage | Observer predicate |
| --- | --- |
| `infrastructure`, `refresh` | Confirm the permitted runtime lifecycle and independent store; verify initial provisioning or the existing state and fencing prerequisites. |
| `credentials` | Establish the recorded fresh-empty identity custody or exact retained keyrings and data authority; check the independent store separately from serving readiness. |
| `external-credentials`, either GitHub stage | Establish the runtime cannot activate an unapproved legacy deployment through the credential or environment setting changes. |
| `argocd`, `cluster-closed` | Verify the private gated bootstrap. The consumer gate stays closed before and after apply. Ordinary setup stops at an applied recovery access fence. |
| `candidate-staging` | Verify the closed root; after staging, verify synchronized root and infrastructure evidence and the suspended publisher's exact candidate image. |
| `certificate-registration` | Verify the closed candidate, no competing writer or publication, and the authorized empty or retained registration source; after apply check the registered targets and confirmed intent. |
| `certificate-issuance` | Verify the infrastructure certificate store ARN, generation and both target UIDs. First use requires confirmed empty registration and empty history; retained issuance requires confirmed ready registration and the exact verified current version. After apply verify private issuance and a suspended publisher with consumers closed. |
| `certificate-first-use` | Verify the empty registration and exact suspended publisher with no other publication attempt; after submission identify the one authorized Job while consumers stay closed. |
| `certificate-ready` | Verify the completed first-use Job identity, publication and runtime image evidence, current durable and serving pair; after apply verify confirmed ready registration with consumers closed. |
| `cluster` | Verify ready TLS and the exact confirmed registration. Without activation evidence the site is closed or internal before apply and internal after it: no public route, the server at zero replicas and the artifact cleanup suspended. With evidence also verify the activation and data authority. The site is then internal or ready before apply, with disposable recovery also closed, and ready after it. |
| `deployment` | Verify the ready runtime and exact immutable candidate evidence. The stage only records the deployment plan. |

The setup command invokes the certificate bootstrap, first-use manifest
preparation and certificate verification tools, validates their inputs and output,
and binds separate approvals to their mutations. It verifies the confirmed
`BootstrapIntent` of the form
`registered:GENERATION:CLUSTER_UID:SERVING_SECRET_UID:empty|ready` and the actual target UIDs
before issuance and activation. For a legacy migration, the certificate verifier's
`--legacy-migration --cluster-uid UID` path is used with the independently pinned
cluster and serving Secret UIDs. Before disarming the legacy Certificate, setup
records the successful verification and consumed `cluster-closed` approval in
the environment's private operator ledger. Registration and interrupted migrations
require this receipt and a bootstrap verification of the retained pair at the
pinned serving target, including when the target metadata has already been migrated.
For first use, the workflow stops after the approved Job submission if the
independently verified version, fingerprint, publication platform record or Job
UID is still pending. Resume at `certificate-ready` after successful publication
and the required evidence has been recorded.

If registration or readiness confirmation was interrupted, independently reconcile
the [registration lock](#registration-lock) and verify the original authorization and exact pending
`BootstrapIntent`. Pass that intent using `--resume-intent INTENT` to both the new
`plan` and its approved `apply`, or to `run --from-stage certificate-registration`
or `run --from-stage certificate-ready` for a fresh interactive approval. The
pending intent and independently prepared bootstrap plan are bound to the approval.
A registration of a former runtime is ended during the [Runtime Rebuild](#runtime-rebuild), before the next one is created.

The generated credential writer runs only inside the reviewed `credentials` stage.
The first keyring write requires a consumed environment approval and verified custody. Every subsequent observation must match
the original reservation, first write and confirmation to the exact current ARN
and version. Independently reviewed retained custody uses its own exact pins.
A failed or unavailable runtime check stops the affected stage. Candidate promotion remains a separately
approved operation. Verify the live instance using
[Deployment Verification](#deployment-verification) after promotion.

## Provisioning

The configuration runs in an account prepared by the [account setup](#account-setup), which provides the provisioning role `trove-ENVIRONMENT-deployer`, the permission boundary `trove-ENVIRONMENT-boundary`, the public hosted zone and the state bucket `trove-ENVIRONMENT-tofu-state-ACCOUNT`.
Every role the configuration creates is named `trove-ENVIRONMENT-...` and carries that boundary.
OpenTofu tags the generated credential containers with `Project=Trove` and `Environment=ENVIRONMENT`. The independent certificate store has its own [registration tags](#stored-certificate).

Trusted setup requires the exact `certificate_secret_arn`, a verified provisioning-only store policy and an independently allocated `certificate_publisher_generation` before infrastructure planning. Setup uses `certificate.generation` from the reviewed descriptor. It checks the applied generation, role ID and ARN against the live EKS issuer, IAM role, trust and permissions.
Verify the independent certificate store before planning. Run the `infrastructure`, `refresh` and `credentials` stages under
[Operator Environment Setup](#operator-environment-setup) in that order. They
derive backend and variable inputs from the external descriptor, retain the
separate state keys, record the private endpoint addresses and initialize or
adopt generated credentials after the independent certificate store and custody
checks. Site variable files in the Terraform directories would compete with
the descriptor and are refused by setup.

The operator requires a full refreshed plan saved with `-out` for infrastructure changes.
The check block `deploy_function_not_blocked` reads the exact deployment function and reports if its reserved concurrency is zero. An absent function can report a lookup warning before first creation or after runtime removal.

The `credentials` stage generates eight values listed under [Identity and Storage](#identity-and-storage).
It passes them to the AWS CLI on standard input. Values stay out of OpenTofu state,
files, command arguments and output. For maintenance in a closed environment, use
`plan credentials` to review the exact keep and generate lists. Approve
`apply credentials --record RECORD --approve SHA256` only for the expected empty
containers. Existing values are kept. Rotation requires separate review and
coordination with each consumer, including the database for a login change.

Use the reviewed `external-credentials` stage for `identity-provider-credentials`,
`inference-provider-key` and `directory-credentials` before cluster setup.
It checks the configured sources, keeps matching values and refuses different
values. The [generated credential helper](tools/write_aws_secrets.py) has no
standalone write mode and cannot create or replace the certificate store.
The source identity keyring and the inference keyring are never replaced, because retained data and platform credentials need them.

The node group runs two on-demand `t3.large` amd64 nodes.
IAM cannot restrict the instance types of a managed node group, so `eks.tf` fixes the instance type, capacity type and size, and the apply fails when EKS reports other values.
During approved environment retirement, Secrets Manager deletes dev secrets immediately and keeps deleted secrets recoverable for seven days in other environments.
`secret_recovery_window_days` overrides either default.
The secret containers have destroy protection in OpenTofu in every environment.

### Kubernetes API Access

The `api_access` variable selects one of two settings.
Both keep private access for nodes, pods and other clients in the private subnets, and both give the provisioning role an EKS access entry with cluster administration.

| Setting | Access from outside the VPC |
| --- | --- |
| `development` | Public endpoint restricted to the CIDR blocks in `api_allowed_cidrs`. |
| `production` | No public endpoint. A `t3.micro` instance in a private subnet with no inbound access forwards a local port through AWS Systems Manager Session Manager. |

The production setting also sends the control plane's `audit` and `authenticator` logs to the CloudWatch log group `/aws/eks/trove-ENVIRONMENT/cluster`, kept for seven days. The development setting keeps no control plane logs.
The log group exists in both settings, so it is never deleted while EKS still writes to it.
If the group exists outside the state, an apply fails with `ResourceAlreadyExistsException`; import the group with `tofu import aws_cloudwatch_log_group.cluster /aws/eks/trove-ENVIRONMENT/cluster` or delete it first.
Switching settings changes the cluster in place and adds or removes the instance, its role, profile and security group. The instance keeps no state. A change that removes or replaces a runtime resource, including a replacement of the instance after an Amazon Linux image update, requires the reviewed runtime removal and restoration procedure.
For production API access, install the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) for the AWS CLI. Its macOS package installer needs administrator rights. The signed `session-manager-plugin` binary from the macOS bundle also works from a directory on `PATH`.
Wait for the instance to report `Online`. Use the [setup connection](#planning-and-applying) for the private API. Setup supplies `kubernetes_api_url=https://127.0.0.1:8443` and verifies TLS against the original cluster endpoint name. If session termination fails, reconcile the exact session ID before retrying.

In the production setting, the endpoint's name resolves only to private addresses, and a request to it from outside the VPC times out.

### Cluster Prerequisites

The infrastructure configuration creates the cluster with its node group, the managed add-ons for the Amazon VPC CNI, kube-proxy, CoreDNS and the EBS CSI driver, and the IAM roles below.
The VPC CNI runs with native network policy enforcement disabled and `ANNOTATE_POD_IP=true`.
Volumes that the EBS CSI driver creates carry the deployment tags.

The cluster configuration installs only Argo CD, its project and the root Application.
Every other component in the cluster is an Argo CD Application or a resource in the AWS overlays, so one commit defines it:

- Calico in policy-only mode, from the [Tigera operator chart](argocd-apps/aws/calico.yaml), with an `Installation` using `kubernetesProvider: EKS`, `cni.type: AmazonVPC` and BGP disabled. Later sync waves start once the `Installation` reports ready. See [Cluster and Network](#cluster-and-network).
- The [`trove-ebs` StorageClass](infrastructure/aws/storage-class.yaml) described under [Cluster and Network](#cluster-and-network).
- The [AWS Load Balancer Controller](argocd-apps/aws/aws-load-balancer-controller.yaml) in `kube-system` with the service account `aws-load-balancer-controller`, the role from `load_balancer_controller_role_arn`, and the `region` and `vpc_id` outputs as settings, because pods cannot reach instance metadata. Its Shield, WAF and WAFv2 integrations are disabled, because the account boundary denies them. The deployment tags are its default tags, and cert-manager issues its webhook certificate.
- cert-manager with the role from `cert_manager_role_arn`, which may change only the TXT record `_acme-challenge.HOSTNAME` in the hosted zone `hosted_zone_id`, the DNS-01 issuer and the [platform certificate](infrastructure/components/certificate-issuance/certificate.yaml), as described under [Identity and Storage](#identity-and-storage).
- External Secrets with the role from `secret_reader_identity`, as described under [Identity and Storage](#identity-and-storage).
- The Barman Cloud plugin of CloudNativePG, as described under [Backups](#backups).

## Cluster and Network

- Use a dedicated IPv4 EKS cluster with Linux EC2 nodes, Kubernetes 1.35 or later, and an ImageVolume-capable runtime.
  Kubernetes enables ImageVolume by default from 1.35, and the Amazon Linux 2023 EKS-optimized AMIs ship containerd 2.x, which supports it.
  Restrict pod access to EC2 instance metadata; the node launch template requires IMDSv2 with a hop limit of one. [CloudNativePG ImageVolume requirements](https://cloudnative-pg.io/docs/1.30/imagevolume_extensions/) and [EKS AMI releases](https://github.com/awslabs/amazon-eks-ami/releases).
- Use Amazon VPC CNI for pod networking and Calico in policy-only mode for Kubernetes NetworkPolicy enforcement.
  The Traefik and dashboard Services translate Service ports to different container ports, outside the native VPC CNI policy engine's supported configuration.
  Follow the Calico installation guidance for pod IP annotation and keep native VPC CNI policy enforcement disabled.
  EKS can replace the private addresses of its API at any time. Two Calico policies therefore admit the Service `kubernetes` in `default` instead of addresses: [`allow-kubernetes-api-egress`](infrastructure/aws/api-egress.yaml) for the database pods, Traefik and the backup alert, and `allow-certificate-publisher-api-egress` in the [publisher component](infrastructure/components/certificate-publication/publisher.yaml). Calico admits the addresses and the port of the Service's endpoints and follows them when EKS moves the API, without a new plan. No other pod in `trove` may connect to them. [Calico service rules](https://docs.tigera.io/calico/latest/network-policy/policy-rules/service-policy) and [EKS network interfaces](https://docs.aws.amazon.com/eks/latest/userguide/network-reqs.html).
  Use node security groups for these workloads. [EKS native policy considerations](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html#cni-network-policy-considerations), [EKS alternate network policy support](https://docs.aws.amazon.com/eks/latest/userguide/alternate-cni-plugins.html), and [Calico policy-only setup for EKS](https://docs.tigera.io/calico/latest/getting-started/kubernetes/managed-public-cloud/eks/).
- Install the EBS CSI driver and provide a `trove-ebs` StorageClass backed by `ebs.csi.aws.com` with encrypted gp3 volumes, `WaitForFirstConsumer` and reclaim policy `Retain`.
  Both database claims use this class.
  Each database has one instance. [Amazon EBS CSI driver](https://docs.aws.amazon.com/eks/latest/userguide/ebs-csi.html) and [Kubernetes StorageClasses](https://kubernetes.io/docs/concepts/storage/storage-classes/).
- Install the AWS Load Balancer Controller and reserve one Elastic IP per public NLB subnet.
  The supplied Traefik values configure TCP listeners on 80 and 443, IP targets, cross-zone balancing and disabled client IP preservation.
  Traefik terminates TLS and verifies the backend TLS identity.
  Publish an IPv4 DNS record for the site hostname that reaches this NLB.
  The server and realm import Job also reach this hostname, so their private node subnets need a route to the public NLB addresses.
  Verify the return path from both workloads. [AWS Load Balancer Controller Service annotations](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/service/annotations/) and [NLB target group attributes](https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html).
- Use regional S3 and STS interface endpoints with private DNS, and admit the workloads on TCP 443 in endpoint security groups.
  For S3, enable private DNS for in-VPC traffic by clearing the inbound-Resolver-only setting.
  Confirm that both the regional S3 service name and the bucket host used by the SDK resolve to the endpoint IPs.
  The External Secrets controller also needs regional STS and Secrets Manager access, which can use their private endpoints.
  An interface endpoint [keeps its addresses](https://docs.aws.amazon.com/vpc/latest/privatelink/create-interface-endpoint.html) for its lifetime. When an endpoint is created again, plan and apply both configurations, which writes the new addresses into the NetworkPolicies. [S3 private DNS](https://docs.aws.amazon.com/AmazonS3/latest/userguide/privatelink-interface-endpoints.html), [STS VPC endpoints](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sts_vpc_endpoint_create.html), and [Secrets Manager VPC endpoints](https://docs.aws.amazon.com/secretsmanager/latest/userguide/vpc-endpoint-overview.html).

## Identity and Storage

Register the EKS OIDC provider in IAM.
Each role trusts that provider for `sts:AssumeRoleWithWebIdentity`, with an exact subject below and audience `sts.amazonaws.com`.
The pinned External Secrets chart disables its cluster-wide TokenRequest rule on EKS.
The Helm release creates the controller's `external-secrets/external-secrets-sa` ServiceAccount, which the store references.
The namespaced RoleBinding lets the controller request tokens for that same ServiceAccount.
Use distinct roles for the Trove server and External Secrets accounts.
See [EKS service-account roles](https://docs.aws.amazon.com/eks/latest/userguide/associate-service-account-role.html) and [External Secrets AWS authentication](https://external-secrets.io/latest/provider/aws-access/#eks-service-account-credentials).

| IRSA trust subject | Permissions |
| --- | --- |
| `system:serviceaccount:trove:trove-server` | `s3:ListBucket` (for HeadBucket) and `s3:GetBucketVersioning` on `arn:aws:s3:::BUCKET`. Grant `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` on `arn:aws:s3:::BUCKET/*`. `secretsmanager:CreateSecret`, `secretsmanager:PutSecretValue` and `secretsmanager:GetSecretValue` on the platform inference credentials `trove-ENVIRONMENT-inference-platform-*`. |
| `system:serviceaccount:trove:trove-database-operator` | `secretsmanager:GetSecretValue` on the `inference-provider-key` secret, and `secretsmanager:CreateSecret` and `secretsmanager:GetSecretValue` on `trove-ENVIRONMENT-inference-platform-*`, to carry a key over to the next route generation and to recover a first write whose response was lost. Only the `provision-inference` container of the operator Job receives these credentials, as described under [Inference Provider](#inference-provider). |
| `system:serviceaccount:external-secrets:external-secrets-sa` | `secretsmanager:GetSecretValue` on the exact application secret ARNs for this deployment. |
| `system:serviceaccount:trove:trove-certificate-publisher` | `secretsmanager:DescribeSecret`, `secretsmanager:ListSecretVersionIds`, `secretsmanager:GetSecretValue`, `secretsmanager:PutSecretValue` and `secretsmanager:UpdateSecretVersionStage` on the independently configured exact certificate store ARN, subject to its generation registration and retained role-ID fence. Absent in `tlsrehearsal`. |
| `system:serviceaccount:cert-manager:cert-manager` | `route53:ChangeResourceRecordSets` on the hosted zone, limited to the TXT record `_acme-challenge.HOSTNAME`, `route53:ListResourceRecordSets` on the hosted zone and `route53:GetChange`. |
| `system:serviceaccount:trove:trove-db` and `system:serviceaccount:trove:keycloak-db`, one role each | `s3:ListBucket` on the backup bucket, and `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/databases/CLUSTER*` of its own cluster. Barman Cloud checks the bucket with HeadBucket, which needs `s3:ListBucket` without a prefix condition, so each role can list the key names of the whole bucket. |
| `system:serviceaccount:trove:trove-artifact-cleanup` | `s3:GetBucketVersioning` on `arn:aws:s3:::BUCKET`, `s3:ListBucket` on it limited to the prefixes `study-export-archives/` and `derived/`, and `s3:DeleteObject` on `arn:aws:s3:::BUCKET/artifacts/*`, `arn:aws:s3:::BUCKET/study-export-archives/*` and `arn:aws:s3:::BUCKET/derived/*`. It cannot read or write objects. |
| `system:serviceaccount:trove:trove-artifact-backup` | `s3:ListBucket` on the artifact and backup buckets, `s3:GetObject` on `arn:aws:s3:::BUCKET/*`, `s3:PutObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/artifacts/*` and `arn:aws:s3:::BACKUP_BUCKET/keyring-versions/*`, and `secretsmanager:DescribeSecret` on the `source-identity-keyring` secret. |
| `system:serviceaccount:trove:trove-backup-alert` | `sns:Publish` on the report topic `trove-ENVIRONMENT-spend-reports` of the account stack. |

Create a dedicated, same-region, general-purpose S3 bucket with a dot-free name, Block Public Access and default encryption.
SSE-S3 works with the permissions above.
Keep the bucket unversioned from creation.
In AWS web identity mode, Trove checks bucket existence and versioning at serving startup and checks versioning before every upload.
Enabled or suspended versioning, a missing bucket, or a failed status check prevents startup.
The S3 provider also checks versioning before each artifact deletion in both credential modes.
The versioning check and the object operation use separate S3 requests, so versioning can change between them.
Use IAM to restrict `s3:PutBucketVersioning` to designated bucket administrators and keep versioning disabled for this bucket.
The bucket policy from OpenTofu denies it to every principal except the provisioning role and denies requests without TLS.

A second bucket of the same kind holds the backups described under [Backups](#backups).
The bucket policy requires TLS and limits writes and multipart aborts to the three backup roles and the provisioning role. Only the provisioning role can delete objects or versions.
The policy uses the exact account-qualified, root-path IAM role names declared by the configuration, independently of the created workload roles.
The exceptions only limit the deny; the workload policies still grant the individual actions and prefixes.
The backup bucket retains [version history](#backups).
The S3 interface endpoint's policy admits requests only to the artifact and backup buckets and reads of the ECR image layer bucket `prod-REGION-starport-layer-bucket`, from which nodes pull the EKS add-on images.
With private DNS, requests in the VPC to the regional S3 names of this region pass the endpoint, and a request to another bucket fails with `403 AccessDenied`, for example an agent update on the Session Manager instance.
Requests to other names, such as another region's, leave through the NAT gateway, so the limit holds for the pods whose NetworkPolicies admit only the endpoint addresses: the server, the artifact cleanup, the database pods and the artifact copy.
The server and cleanup roles have no access to it, and the database backup roles have none to the artifact bucket.
See [S3 permissions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_s3.html), [HeadBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadBucket.html), [S3 Versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html), and [Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html).

Set `S3_AUTH_MODE=aws-web-identity`, `S3_BUCKET`, and `S3_REGION` through the AWS application overlay.
The IRSA webhook supplies `AWS_ROLE_ARN` and the projected file identified by `AWS_WEB_IDENTITY_TOKEN_FILE`.
Leave `S3_ENDPOINT`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `AWS_ENDPOINT_URL`, `AWS_ENDPOINT_URL_STS` and `AWS_ENDPOINT_URL_S3` unset.

OpenTofu creates these Secrets Manager containers without values. The `credentials` and `external-credentials` stages initialize the required values before synchronization, as described under [Provisioning](#provisioning).
The shared ExternalSecret definitions map all but `inference-provider-key` to Kubernetes Secrets; the secret reader role cannot read that one.

| Secret name | Value |
| --- | --- |
| `server-db-credentials` | JSON with `username` set to `trove` and a `password`. |
| `server-runtime-db-credentials` | JSON with a restricted runtime `username` distinct from `trove`, and a `password`. |
| `server-cleanup-db-credentials` | JSON with the `username` of the artifact cleanup login, distinct from `trove` and the runtime login, and a `password`. |
| `keycloak-db-credentials` | JSON with `username` set to `keycloak` and a `password`. |
| `keycloak-admin-credentials` | JSON with `username` and `password`. |
| `server-credentials` | JSON with `KEYCLOAK_CLIENT_SECRET`. |
| `source-identity-keyring` | Complete keyring JSON. See [Source Identity Encryption Keys](README.md#source-identity-encryption-keys). |
| `identity-provider-credentials` | JSON with `clientSecret`, the client secret that the identity provider issued. Read only with an identity provider and written by the operator, as described under [Identity Provider](#identity-provider). |
| `inference-keyring` | Keyring JSON in the format of the source identity keyring. It seals the platform inference credentials. Read only with an inference provider. |
| `inference-provider-key` | The inference provider's key as a string. Read only by the database operator with an inference provider and written by the operator, as described under [Inference Provider](#inference-provider). |
| `directory-credentials` | JSON with `password`, the password of the credential that the institution issued for the directory lookup. Read only with a directory and written by the operator, as described under [Directory Lookup](#directory-lookup). |

With the production issuer, cert-manager issues the certificate for the hostname into `trove-main-tls-issued`. The certificate publisher persists and verifies the current version before updating `trove-main-tls-secret`, which Traefik, Keycloak, the server and the web pods mount. Cert-manager renews it after two thirds of its lifetime, 30 days before a 90-day certificate expires.
It uses the Let's Encrypt production endpoint, because the server and the realm import verify the chain and hostname, which a certificate from the Let's Encrypt test issuer fails.
Let's Encrypt issues at most five certificates for the same hostname in seven days; see [Let's Encrypt rate limits](https://letsencrypt.org/docs/rate-limits/).
A deployment therefore keeps its certificate in Secrets Manager and reuses it when the cluster is built again, as described under [Stored Certificate](#stored-certificate).
See [Production Transport](README.md#production-transport) for the shared trust and renewal behavior.

A renewed certificate needs no restart.
Traefik serves it as soon as the Secret changes.
The kubelet updates the mounted certificate files within about a minute of that change, plus some jitter.
The server and web pods check their files once a minute, so they use the renewed certificate for new connections within about two minutes of the Secret update; Keycloak checks once an hour.
Traefik verifies the chain and hostname of these backends, so it also accepts a backend's earlier certificate until that one expires.

### Recording a Renewal

The descriptor and its activation record name the certificate version and its fingerprint, and every setup stage compares them with the store. After a renewal, record the new version before the next stage. A reset reads the version itself.

```sh
python3 tools/setup_aws_environment.py "$SITE" record-renewal
python3 tools/setup_aws_environment.py "$SITE" record-renewal --approve "$APPROVAL"
```

The first command verifies the stored version with [`verify_aws_certificate.py`](tools/verify_aws_certificate.py): its chain, hostname and validity, the registration and the serving Secret with its annotations. It prints the change and its approval hash. Like every command that reads the cluster, it initializes the OpenTofu backend and writes the scoped kubeconfig; the descriptor and the activation evidence stay unchanged. The second repeats the verification, creates a new activation record next to the earlier one and changes only `current_version`, `leaf_sha256` and the `activation_evidence` reference in the descriptor. An existing record with another content is never replaced. The command stops if a publication is outstanding, if the registration names another cluster or serving Secret than the activation record, or if the previous version in the store is not the pinned one, for example after two renewals. Neither writes to AWS or the cluster. With the private API setting, both need an open [`connect` session](#planning-and-applying).

### Recording a Deployment

The descriptor and its activation record name the candidate that the setup stages compare with the live root. The Deploy workflow and the operator command under [Revision and Image Digests](#revision-and-image-digests) change only the root. Before the next setup stage, record the candidate that runs. A reset records its candidate itself.

Save the `candidate.json` of the deployment under a new name next to the descriptor, for example `candidate-REVISION.json`, and keep the earlier file:

```sh
python3 tools/setup_aws_environment.py "$SITE" record-deployment --candidate "$CANDIDATE"
python3 tools/setup_aws_environment.py "$SITE" record-deployment --candidate "$CANDIDATE" --approve "$APPROVAL"
```

The first command validates the candidate and requires that the live root selects exactly its revision, its four image digests and its validator identity, and that Argo CD has finished deploying it, with the same checks as the release confirmation of the Deploy workflow: the compared source and the last sync are this candidate's, the sync succeeded at this revision, and the root with its children is synced and healthy. It prints the change and its approval hash. Like `record-renewal`, it initializes the OpenTofu backend and writes the scoped kubeconfig; the descriptor and the activation evidence stay unchanged. The second repeats these checks, creates a new activation record next to the earlier one and changes `candidate`, `candidate_sha256` and `activation_evidence` in the descriptor. Neither writes to AWS or the cluster. With the private API setting, both need an open [`connect` session](#planning-and-applying).

The first recorded deployment of a site with first-use issuance also changes the certificate's `source` to `retained` and removes the evidence of the first publication, which belongs to the earlier candidate. The command then names the completed first-use Job. Delete that Job before the next stage, because it refers to the earlier image.

The OpenTofu state keeps the candidate of the last `cluster` stage. The next `cluster` stage accepts that candidate, compares the live root and the running images with the recorded one, and updates the state. Run it before a GitHub or `deployment` stage, which require the recorded candidate in the state.

### Stored Certificate

The independent environment store `tls-certificate` contains one JSON value with `tls.crt` and `tls.key`. OpenTofu manages the generation-specific publisher role, reads store metadata and its resource policy, and leaves all certificate values outside its state. The publisher uses the regional Secrets Manager endpoint and the standard Secrets Manager encryption key.

Each trusted infrastructure deployment supplies an independently allocated `certificate_publisher_generation`. The publisher role's name includes a hash of this generation and the EKS OIDC issuer. The role trusts only that issuer and the publisher service account, and its five Secrets Manager permissions require the exact store ARN, environment, hostname, generation and a confirmed registration intent. The infrastructure outputs identify its role ARN and immutable IAM role ID.

The retained store policy belongs to the provisioning identity outside the runtime state. A provisioning-only policy closes access during removal and before a new publisher is created. An active policy exempts only the provisioning role and sessions of the independently recorded publisher role ID from the store-wide deny. A role deleted and recreated under the same name has a different ID. AWS evaluates this policy for every request, so the provisioning-only policy also stops sessions that were issued before. Never reauthorize a retired role ID or reuse a prior generation. From `TroveInfrastructure`, render the policy JSON for review:

```bash
python3 tools/certificate_publisher_identity.py --arn "$CERTIFICATE_ARN" --environment "$EXPECTED_ENVIRONMENT" --closed
python3 tools/certificate_publisher_identity.py --arn "$CERTIFICATE_ARN" --environment "$EXPECTED_ENVIRONMENT" --publisher-role-id "$CERTIFICATE_PUBLISHER_ROLE_ID"
```

Changing this policy requires separate approval, exact readback and serialization with registration. Do not infer completed revocation or drained promotions from a successful policy read, a role deletion, the absence of Jobs, a quiet interval or the current version alone. A registration is never replaced in place. After the runtime is removed, `bootstrap_aws_certificate.py --end-registration` ends it, as described in [Runtime Rebuild](#runtime-rebuild), step 4. The next runtime then imports the unchanged pair with a retained authorization.

The operator owns registration in the store's tags. `Environment` and `Hostname` identify the intended deployment, and `managed-by` must equal `external-secrets`. `ActiveGeneration`, `ClusterUID` (the `kube-system` namespace UID), and `ServingSecretUID` (the `trove/trove-main-tls-secret` UID) identify the only active publishing target. `ServingBootstrap` is `empty` for an explicitly authorized first-use target or `ready` for a target seeded with a verified current pair. The provisioning identity owns all eight tags, including `BootstrapIntent`, which must exactly equal `registered:<generation>:<clusterUID>:<servingSecretUID>:<empty|ready>` for an active registration. The independent private deployment record pins the complete ARN, current version, public leaf fingerprint, registered generation and immutable publisher role ID. An ARN change, missing history or inconsistent tags require a reviewed recovery procedure.

### Certificate Bootstrap

Use [Operator Environment Setup](#operator-environment-setup) with the verified published server image containing `publish-certificate`. The following checks apply to its reviewed stages. The initial cluster configuration is closed. It stages the [publisher component](infrastructure/components/certificate-publication) suspended, omits the [platform Certificate](infrastructure/components/certificate-issuance), disables Traefik's Deployment and public Service, removes the platform ingress routes and Keycloak workloads, and selects the [closed apps overlay](apps/closed). This overlay retains the Argo CD Application so it can prune existing consumer workloads. The isolated `tlsrehearsal` environment keeps its existing test issuer and consumers separate from the trusted publisher.

The infrastructure input `certificate_secret_arn` is the exact ARN of the independently verified retained store. Set `certificate_publisher_generation` before infrastructure planning. Pin the role ID from the infrastructure outputs and supply it as `--publisher-role-id` to certificate bootstrap and registered serving verification. The generation in the cluster inputs must match the infrastructure generation. The cluster inputs follow this stage contract:

| Stage | `certificate_generation` | `certificate_serving_ready` | `certificate_candidate` |
| --- | --- | --- | --- |
| Closed setup and candidate staging | Unset | `false` | Unset |
| Registered issuance or recovery | Registered `ActiveGeneration` | `false` | Verified immutable candidate |
| Verified readiness | Same registered generation | `true` | Same verified candidate |
| Isolated rehearsal | Unset | `false` | Unset |

The candidate object maps `revision` to `sourceRevision`, `server_digest` to `images.server.digest`, `web_digest` to `images.web.digest`, `fhir_validator_digest` to `images.validator.digest`, `document_extractor_digest` to `images.authoring.digest`, and `fhir_validator_identity` to `validatorIdentity` in the publication evidence. After applying the closed setup, the reviewed setup integration stages that candidate in the root and the suspended publisher before supplying the candidate object and registered generation to Terraform. Operator approval and independent checks of the serving record and data authority are required for activation.

1. With the environment's provisioning role, verify the intended account, region, hostname, exact retained store ARN and current version against the private environment record. Check chain, validity, hostname, key match and recorded fingerprint in memory. Refuse deletion in progress, ambiguous metadata or versions, missing history, or an unexpected store. Create an empty store only for independently authorized first issuance. Record its ARN and set the `Environment`, `Hostname` and `managed-by=external-secrets` tags before planning `terraform/aws`.
2. For a legacy migration, fence public access, consumers, outstanding publisher attempts and legacy transfers independently. Pause reconciliation and retain the legacy Certificate object and serving Secret for verification. The `cluster-closed` stage verifies the live pair and Certificate identity and saves the [pre-disarm receipt](#tls-registration-and-runtime-fencing) before applying the closed plan. Preserve the serving Secret UID. Before registering the retained pair, confirm the legacy writer is gone. The `certificate-registration` stage pauses the reconciling controllers itself, as in [Controller Pause](#controller-pause), so end the earlier pause of reconciliation before planning it. For a rebuild, end the former registration first, as in [Runtime Rebuild](#runtime-rebuild), step 4.
3. Apply the infrastructure with the exact `certificate_secret_arn` and independently allocated `certificate_publisher_generation`, after verifying the provisioning-only store policy. Pin the new role ID, verify its trust and permissions, and obtain separate approval to install the corresponding active store policy. The new role cannot publish until the store registration matches its generation. Bootstrap the cluster from a reviewed revision containing these gates. Leave `certificate_generation` and `certificate_candidate` unset and set `certificate_serving_ready=false`. Use `candidate-staging` to set the closed root to the approved published candidate. Wait for the closed root and infrastructure Applications to synchronize and confirm the suspended CronJob has the exact candidate server digest; all consumer exposure stays closed at this stage. The two TLS Secrets are operator-owned, outside Git and Argo CD.
4. On the independently verified cluster, `certificate-registration` seeds absent `trove-main-tls-issued` and `trove-main-tls-secret` from the same verified current pair. Add the cert-manager Certificate name and issuer annotations to the issuance Secret only (`trove-main-tls-cert`, `letsencrypt-prod`, `ClusterIssuer`, `cert-manager.io`). For a seeded serving pair, set `trove.schmiedmayerlab.org/tls-generation` to the registered generation and `trove.schmiedmayerlab.org/tls-version` to the exact verified `AWSCURRENT` version ID. For first issuance, precreate the named targets with empty TLS fields only under explicit first-use authorization and verify the adapter's empty-target annotation contract. On retry preserve matching material and stop on conflicting or replaced targets. Read both back and record their identities without logging values.
5. The provisioning identity registers `ActiveGeneration`, `ClusterUID`, `ServingSecretUID`, `ServingBootstrap` and the matching `BootstrapIntent`. Use `ready` only for a previously verified seeded pair and `empty` only for an independently authorized empty history and target. Read all eight tags back, compare both live UIDs, the verified version or authorized empty state, and seeded pairs and annotations. The `certificate-issuance` stage supplies the registered generation and verified candidate using the mapping above. Keep `certificate_serving_ready=false`. Activation reads the actual root and infrastructure Applications, rendered publisher CronJob and publisher ServiceAccount. It requires their synchronized revision and images to agree with the immutable candidate and the service account role annotation to match the independently verified generation-specific role. The activation marker retains the reviewed inputs at its original indexed state address. A separate in-place refresh resource forces candidate evidence and certificate registration reads during every active apply, including saved plans and retries. The fresh store metadata must match all eight tags from the plan, including the exact generation, bootstrap state, both target UIDs and confirmed registration intent. Activation also verifies the exact retained policy and rereads the IAM role ID and OIDC trust during apply. Immediately before applying, recheck the actual cluster and serving Secret UIDs against the registration, verified store version and intended bootstrap state. Prevent concurrent deployment or registration writes throughout the sequence. The Certificate can now start issuance; automatic publication is still suspended.
6. For an empty registration, wait for the intended Certificate to issue. The publisher CronJob stays suspended. Review the `certificate-first-use` plan and its `first-use-job.json`. The [preparation helper](tools/prepare_certificate_first_use.py) builds one deterministic manifest from the suspended publisher, its live ServiceAccount, the independently pinned generation-specific role ARN, complete Job and Pod inventories and the pinned candidate. Check the generation, target UIDs, root and infrastructure revisions, exact server digest, service account, environment and store ARN. A change to the ServiceAccount snapshot after review requires a new plan. The Job uses `command: ["./TroveServer", "publish-certificate"]` and `args: ["--first-use"]`. The scheduled CronJob has no first-use arguments. Only the approved apply submits this manifest. Reconcile its returned UID in `first-use-job-identity.json` with the completed Job. Verify the published pair, `AWSCURRENT`, both UIDs and serving annotations. Record the [publication evidence](#operator-environment-setup) before resuming at `certificate-ready`. Never repeat submission to recover a missing receipt.
7. For first use, the provisioning identity alone confirms `ServingBootstrap=ready` and the matching state-bound `BootstrapIntent` in `certificate-ready` after verifying the authorized publication. For a ready seeded or newly published pair, review the activation evidence and plan `cluster` with the same verified candidate and `certificate_serving_ready=true`. Immediately before applying that plan, the operator reads all eight registration tags and both live UIDs again, verifies the serving generation and `AWSCURRENT` version annotations against the verified stored pair, and confirms no other publication attempt is active. The activation apply rechecks the registration snapshot before changing the root. This unsuspends scheduled renewal and starts the consumers, without public access until `public_access` is true as well. Reconcile and verify the resulting live gateway and consumers. An independently reviewed closure must unset `certificate_generation` and `certificate_candidate`, set `certificate_serving_ready=false` and pass [`--close-public-access`](#archive-generations). Confirm the public Service, ingress, consumer workloads and outstanding Jobs are gone before changing registrations. The publisher cannot change registration metadata.

The publisher mounts the issuance Secret read-only at `/var/run/trove/tls-issued/`, with an optional volume so recovery of an already promoted durable version can proceed without issuance files. New issuance still requires a valid pair. The command is `./TroveServer publish-certificate`. The site sets `TROVE_ENVIRONMENT`, `TROVE_TLS_HOSTNAME`, `TROVE_TLS_SECRET_ARN`, `TROVE_TLS_ACTIVE_GENERATION` and `AWS_REGION`; IRSA supplies `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`. The Kubernetes service account may get `kube-system` and get/patch the named serving Secret.

The CronJob starts a run every two minutes, and only one at a time. Secrets Manager reads are eventually consistent, so for some minutes after a write the version list and the description of the store can disagree or show the state before it. The run then reads both again every five seconds, with the registration check each time. It waits in the same way when a write received no answer or a server error, and it stops at once when Secrets Manager refuses a write. A run sends each write once. A later run whose reads still show the earlier state can send the same write again. Its version identifier is derived from the certificate, and each move of a label names the version that must hold it, so the repetition neither adds a version nor replaces a newer one. All waits of a run together take at most ten minutes, and the Job ends after twelve. A run that is still waiting then fails with `unsettledHistory`; `uncertainHistory` means that both reads agree on a history that the publisher does not accept.

A failed check stops setup. Reconcile the live registration, outstanding Jobs and consumed approvals before [resuming](#tls-registration-and-runtime-fencing). Never promote an older stored version to retry setup.

#### Controller Pause

While `certificate-registration` seeds the TLS Secrets and registers them, no controller may write certificates or Secrets. The plan shows the pause with the present replicas and automated sync, and its approval covers it. The plan itself changes nothing and refuses controllers that are already stopped and automated sync that is off. After the approval, the `apply` does the following:

1. It records the replicas and the automated sync in `registration-pause-CLUSTER_UID.json` in the operator directory.
2. It sets `spec.syncPolicy.automated.enabled` to `false` for `root-aws`, `infrastructure`, `cert-manager` and `external-secrets-operator`, and waits until their running syncs have ended. The `automated` object stays, because without it a child differs from Git and the root is not `Synced`.
3. It scales the reconciling controllers to zero and leaves the admission webhooks running. It waits until the controller pods are gone, the webhooks are available, and `root-aws` and `infrastructure` are `Synced`.
4. It registers the certificate.
5. It restores the recorded replicas and automated sync, the root last, waits until the controllers run, and deletes the record when two checks 15 seconds apart show the former state. This also happens after a failure or Ctrl-C. The last check then comes more than 30 seconds later, because an interrupted request can still arrive until then.
6. It verifies the registration and the closed site.

A wait that is not met after 5 minutes ends with its cause. The check that then runs is completed first and accepted if it succeeds. If the command is killed, or the controllers do not run again in time, the record stays. The next `plan` or `apply` of `certificate-registration` first ends the pause, and every other stage that uses the cluster is refused until then. If something else changes the replicas or the automated sync meanwhile, the command stops the restore and names what differs. Restore the values of the record, or delete the record if the present state is intended. The record belongs to the operator directory, so keep that directory with the descriptor when you move it.

| Namespace | Scaled to zero | Keeps running |
| --- | --- | --- |
| `cert-manager` | `cert-manager`, `cert-manager-cainjector` | `cert-manager-webhook` |
| `external-secrets` | `external-secrets-operator`, `external-secrets-operator-cert-controller` | `external-secrets-operator-webhook` |

Argo CD compares `infrastructure` with a server-side dry run, which calls both webhooks. Both have the failure policy `Fail`, so without them the comparison fails and the Application becomes `Unknown`. The registration also refuses every other deployment, StatefulSet, DaemonSet, CronJob and unfinished Job in the two namespaces, and every ReplicaSet without one of these deployments as its owner. An active pod must belong to a webhook deployment through its ReplicaSet. The deployment and the pod must use the service account of the webhook, `cert-manager-webhook` or `external-secrets-webhook`.

The webhooks answer admission requests and do not reconcile Certificates or ExternalSecrets. The service account of `cert-manager-webhook` can create Secrets in the namespace `cert-manager`, update its own `cert-manager-webhook-ca` there and create SubjectAccessReviews. Its mutating webhook applies only to new CertificateRequests. The service account `external-secrets-webhook` has no role binding. Neither has an AWS role or permission to write in the namespace `trove`.

The Certificate does not exist before `certificate-issuance`, so the restart of cert-manager requests none. The stage refuses an existing platform Certificate before and after the registration.

#### Registration Lock

A registration that was killed can leave its lock in the state bucket, also after it was confirmed. No command removes it. Confirm on every operator machine that no registration runs, then read the lock from `TroveInfrastructure/aws/account`, with `BUCKET` as `trove-ENVIRONMENT-tofu-state-ACCOUNT`:

```sh
./aws-operator.sh aws s3api head-object --bucket "$BUCKET" --key operator-locks/tls-registration.lock
```

`LastModified` must be the time of the interrupted registration. After approval, delete exactly this lock with its `ETag`, including the quotation marks:

```sh
./aws-operator.sh aws s3api delete-object --bucket "$BUCKET" --key operator-locks/tls-registration.lock --if-match "$ETAG"
```

### Certificate Verification

Before planned removal and after issuance, renewal, or rebuild, verify that the stored version carries `AWSCURRENT`, the independent metadata and actual cluster and serving target agree, the serving Secret’s `trove.schmiedmayerlab.org/tls-generation` and `trove.schmiedmayerlab.org/tls-version` annotations match the registration and `AWSCURRENT` version, and the stored and serving TLS pairs match in memory. Verify chain, hostname, validity and key match. Check the serving Secret resource version before and after the comparison. Verify the public fingerprints at each endpoint under [Certificates and TLS Routes](#certificates-and-tls-routes). A rebuild outside the renewal window must have no new platform CertificateRequest. Record the exact store ARN, publisher role ARN and ID, generation, version, UIDs, public fingerprints, request counts and check outcomes without certificate values. A mismatch, an uncertain operation or a failed read blocks planned removal. Before cluster teardown or runtime removal, close and verify the retained store policy. The budget stop policy can prevent a policy update, so this closure must be separately planned before a spending stop.

### Certificate Issuer

Development, staging and production use the trusted Let's Encrypt production issuer and retain their certificates in Secrets Manager.
Trove staging is a long-running prerelease environment with bounded data. Leave `staging_certificate` false there.
The setting names the Let's Encrypt staging endpoint, which issues untrusted certificates.

Use the [certificate publisher tests](../TroveServer/Tests/TroveServerTests/Unit/CertificatePublisherTests.swift) for renewal and interruption cases. They keep synthetic certificate material in memory.
A cloud rehearsal requires a separately approved disposable environment with its own account, hosted zone, cluster and operator.
The [AWS configuration](terraform/aws) reserves `environment = "tlsrehearsal"` and the hostname `tlsrehearsal.<zone>` for this purpose. Leave `hostname` unset.
Only that environment accepts and requires `staging_certificate = true` in the [cluster configuration](terraform/aws-cluster).
The cluster name, hostname and infrastructure output must agree. Use a bootstrap revision and candidate containing both rehearsal components.

The [infrastructure component](infrastructure/components/staging-certificate) removes the production issuer. The trusted certificate-publication component and role are unavailable in this environment.
It creates `trove-rehearsal-tls-cert` and, together with the [application component](apps/components/staging-certificate), routes all five consumers to `trove-rehearsal-tls-secret`.
The DNS solver uses the rehearsal hostname. Trusted environment setup refuses `tlsrehearsal`. Its separate rehearsal procedure must leave `certificate_secret_arn`, `certificate_publisher_generation`, `certificate_generation` and `certificate_candidate` unset and `certificate_serving_ready=false`.
The realm import and server cannot verify Keycloak with the test issuer, so this rehearsal cannot qualify sign-in or trusted certificate persistence.

### Forced Renewal

Use the local fixtures for routine tests. A cloud rehearsal requires approval for the isolated deployment and the renewal.
Run this Bash block from `aws/account` with `TROVE_ENVIRONMENT` explicitly set to `tlsrehearsal` and `CERTIFICATE_NAME` set to `trove-rehearsal-tls-cert`.
Supply the dedicated kubeconfig path, cluster ARN and hostname from the approved rehearsal record as `REHEARSAL_KUBECONFIG`, `REHEARSAL_CLUSTER_ARN` and `REHEARSAL_HOSTNAME`.

```bash
(
  set -euo pipefail
  [[ ${TROVE_ENVIRONMENT:-} == tlsrehearsal ]] || exit 1
  [[ ${CERTIFICATE_NAME:-} == trove-rehearsal-tls-cert ]] || exit 1
  [[ ${REHEARSAL_HOSTNAME:-} == tlsrehearsal.?* ]] || exit 1
  [[ ${REHEARSAL_CLUSTER_ARN:-} =~ ^arn:aws:eks:[a-z0-9-]+:[0-9]{12}:cluster/trove-tlsrehearsal$ ]] || exit 1
  [[ -f ${REHEARSAL_KUBECONFIG:?} && $REHEARSAL_KUBECONFIG != *:* ]] || exit 1
  export TROVE_ENVIRONMENT
  ./kubectl-operator.sh "$REHEARSAL_KUBECONFIG" bash -euo pipefail -s -- \
    "$REHEARSAL_CLUSTER_ARN" "$REHEARSAL_HOSTNAME" "$CERTIFICATE_NAME" <<'RENEW'
context=trove-tlsrehearsal
[[ $(kubectl config current-context) == "$context" ]] || exit 1
endpoint=$(aws eks describe-cluster --name "$context" --output json |
  jq -er --arg arn "$1" '.cluster | select(.arn == $arn and .tags.Environment == "tlsrehearsal") | .endpoint | select(startswith("https://"))')
[[ $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}') == "$endpoint" ]] || exit 1
k=(kubectl --context "$context" --server "$endpoint" -n trove)
"${k[@]}" get clusterissuer letsencrypt-staging -o json |
  jq -e '.metadata.name == "letsencrypt-staging" and
    .spec.acme.server == "https://acme-staging-v02.api.letsencrypt.org/directory"' >/dev/null
patch=$("${k[@]}" get certificate "$3" -o json | jq -ec --arg host "$2" '
  select(.metadata.name == "trove-rehearsal-tls-cert" and .metadata.namespace == "trove"
    and .spec.issuerRef.name == "letsencrypt-staging" and .spec.issuerRef.kind == "ClusterIssuer"
    and .spec.issuerRef.group == "cert-manager.io"
    and .spec.secretName == "trove-rehearsal-tls-secret" and .spec.commonName == $host and .spec.dnsNames == [$host]
    and .metadata.resourceVersion and .metadata.uid
    and any(.status.conditions[]; .type == "Ready" and .status == "True")
    and all(.status.conditions[]; .type != "Issuing")) |
  [{op:"test", path:"/metadata/uid", value:.metadata.uid},
   {op:"test", path:"/metadata/resourceVersion", value:.metadata.resourceVersion},
   {op:"add", path:"/status/conditions/-", value:{type:"Issuing", status:"True",
    reason:"ManuallyTriggered", message:"TLS rehearsal", lastTransitionTime:(now | todateiso8601)}}]')
"${k[@]}" patch certificate "$3" --subresource=status --type=json -p "$patch"
RENEW
)
```

The patch fails if the Certificate changes after inspection. Stop and review any mismatch.
A higher revision and a new Ready condition show issuance. The rehearsal uses no persistent certificate store.

#### Production issuer renewal

Development, staging and production use `trove-main-tls-cert`. Each forced renewal counts toward the production issuer's rate limit.
Check the issuance history for the exact hostname over the last seven days using `crt.sh` or the [Cert Spotter API](https://sslmate.com/help/reference/ct_search_api_v1).
Obtain separate approval for the environment, account, cluster, hostname and renewal.
Through that environment's operator wrapper, confirm the approved context and endpoint, the production ClusterIssuer `letsencrypt-prod`, the hostname, the issuance target `trove-main-tls-issued` and the serving Secret `trove-main-tls-secret`.
Record the current revision and complete [Certificate Verification](#certificate-verification).
Request renewal of `trove-main-tls-cert` in namespace `trove` with `cmctl renew` using the verified context explicitly.
Wait for a higher revision and Ready condition, then verify the new stored version and all served fingerprints before recording persistence.
An existing ACME authorization can allow renewal without another DNS challenge.

## FHIR Validator and Document Extractor

The [application overlay](apps/aws) runs the pinned FHIR validator and the document extractor from the images `trove-fhir-validator` and `trove-authoring-worker`, by the digests that the deployment sets (see [Revision and Image Digests](#revision-and-image-digests)).

The validator runs in its own pod, `trove-fhir-validator`, behind the Service of the same name.
The worker serves plain HTTP on port 8080, and the server accepts only HTTPS validator URLs outside development, so a [ghostunnel](https://github.com/ghostunnel/ghostunnel) TLS proxy in the same pod serves port 8443 with a certificate for `trove-fhir-validator.trove.svc`.
cert-manager issues that certificate from a private CA in the `trove` namespace, defined in [`internal-tls.yaml`](infrastructure/aws/internal-tls.yaml).
The server sets `FHIR_VALIDATOR_URL` to `https://trove-fhir-validator.trove.svc:8443/validate`.
Its `TLS_CA_FILE` names a file that an init container writes at pod start from the database CA and the private CA's certificate, because the server reads one CA file.
The CA certificate is valid for ten years; the proxy reloads the renewed validator certificate every hour.
The server's trust file changes only when its pod is recreated, so a new CA certificate, for example after the CA's renewal, needs the server pods restarted.
One validator replica with the `Recreate` strategy runs at a time, so validation is unavailable while the validator is replaced, for example during a rollout.
The server reads `FHIR_VALIDATOR_IDENTITY` from its pod annotation `troveplatform.org/fhir-validator-identity`, which the deployment sets from the candidate's `validatorIdentity`, the SHA-256 of [`validator/manifest.json`](validator/manifest.json) at the deployed commit.

The server reaches the extractor only through the Unix socket `/run/trove-authoring/worker.sock`, so the extractor runs as the container `document-extractor` in the server pod and shares the socket directory through a memory-backed volume, which the server mounts read-only.
A separate pod cannot share a Unix socket with the server.

Both run as the users of their Compose services with a read-only root file system, all capabilities dropped, privilege escalation disabled, the runtime's default seccomp profile, the Compose CPU and memory limits, a memory-backed `/tmp` of the Compose size, no environment from the server and no service account token.
The images outside this repository are pinned by digest: the TLS proxy, the AWS CLI of the artifact copy and the Barman Cloud plugin.
Dependabot proposes updates of the TLS proxy and the AWS CLI from the Kubernetes manifests; the plugin's images change together with its chart version in [`barman-cloud-plugin.yaml`](argocd-apps/aws/barman-cloud-plugin.yaml).
The repository's image vulnerability check covers only its own images; scan a new pin of these images with `bash scripts/check vulnerabilities image` on the pulled image before changing it.

The NetworkPolicies in [`validation-network.yaml`](infrastructure/aws/validation-network.yaml) admit only the server to the validator on port 8443 and give the validator no egress; it is also excluded from the shared DNS egress rule, and its pod resolves names only through the loopback address, so lookups fail inside the pod.

The Compose restrictions that Kubernetes cannot express as written:

| Compose restriction | On Kubernetes |
| --- | --- |
| Extractor `network_mode: none` | The sidecar shares the server pod's network namespace. It has no network listener, and the pod annotation `eks.amazonaws.com/skip-containers` keeps the web identity token and role out of it, so it holds no database, identity provider or storage credentials of the deployment. It can open connections to what the server's NetworkPolicies allow: the two databases' ports, Keycloak, the validator, the load balancer addresses on port 443, and the S3 and STS interface endpoints, as well as DNS. The server's NetworkPolicies admit no other S3 address, and the S3 endpoint policy admits only the deployment's buckets and the ECR image layers, so credentials that a compromised extractor brought along do not reach another bucket; STS requests and DNS queries remain as channels out. Accepted. |
| Validator on an internal network | Its own pod with the NetworkPolicies above. The validator's port 8080 stays plain HTTP inside the pod; the NetworkPolicy admits only port 8443. |
| `pids_limit` of both services (validator 128, extractor 16) | Kubernetes has no per-container process limit, and the node group sets no pod process limit. The CPU and memory limits bound a process flood to the container. The extractor runs each document in one child process with CPU time, file size and memory limits. Accepted. |
| Validator `ulimits` `fsize` and `nofile` | The container command sets both limits with Python's `resource` module and then runs the image's entrypoint. |
| `noexec`, `nosuid` and `nodev` on `/tmp` | An `emptyDir` volume has no mount options. Without capabilities or privilege escalation, `nosuid` and `nodev` change nothing; files written to `/tmp` can be executed. Accepted. |
| Compose health checks and `depends_on` | The server starts without waiting for the validator or the extractor and fails closed while either is unavailable. The validator has a startup probe on `/health` and no liveness or readiness probe, because its single worker would delay probes behind a long validation; a hung worker is not restarted. The extractor has no probe, so a hung extractor leaves a retryable extraction lease and the server stays in service. An extractor that exits repeatedly makes the server pod not ready, which removes the server from its Service until the extractor runs again. |

## Artifact Cleanup

The serving process deletes stored objects only when an export attempt fails.
The CronJob `trove-artifact-cleanup` of the [application base](apps/base/server/artifact-cleanup.yaml) runs `TroveServer cleanup-artifacts` from the server image every hour at minute 30 UTC.
Each run claims up to 100 expired unaccepted artifacts under `artifacts/` and the objects of up to 100 abandoned export attempts under `study-export-archives/`, and sweeps unreachable derived artifacts under `derived/`.
A deletion that fails stays claimed in the database for an hour, the job fails, and a later run retries it.
A deleted artifact or export attempt is deleted once more 24 hours later, in case an interrupted upload wrote it again, and then leaves the cleanup queue, so finished work never takes a place in a run's batch.
See [Artifact Storage](../TroveServer/README.md#artifact-storage) for what the command deletes.

The job uses the server's ConfigMap and the database CA, and the login from `server-cleanup-db-credentials`, which the `grant-cleanup` container of the [database operator Job](database-operator/README.md#artifact-cleanup) provisions with only the cleanup privileges.
Its service account carries the cleanup role from the `artifact_cleanup_role_arn` output, described under [Identity and Storage](#identity-and-storage).
The NetworkPolicies `allow-server-to-db-egress` and `allow-server-to-aws-storage` admit it to the database and to the S3 and STS interface endpoints, `allow-dns-egress` admits its name lookups, and no other egress rule selects it.

An existing development deployment takes the CronJob in this order:

1. With consumers closed, review the infrastructure and refresh stages for the cleanup role and `server-cleanup-db-credentials` container. Review the `credentials` plan and confirm that only this new value will be generated before approving it. The operator Job needs this secret; without it the Job fails and the `apps` Application does not update the server.
2. Verify that the reviewed cluster plan passes the cleanup role to the CronJob’s service account before activating consumers.
3. The cleanup schema change requires a compatible database schema before deployment. `migrate --yes` leaves an existing schema unchanged, and the operator Job's grants and Deploy workflow schema check fail when the cleanup function is missing. Bounded `dev` data takes a [reset](#development-database-reset). Existing staging and production databases require a tested forward migration that preserves their data before deploying the change.
Check the last runs and run the job outside the schedule:

```bash
kubectl get cronjob -n trove trove-artifact-cleanup
kubectl get pods -n trove -l app=trove-artifact-cleanup
kubectl create job -n trove --from=cronjob/trove-artifact-cleanup artifact-cleanup-manual
kubectl logs -n trove job/artifact-cleanup-manual
kubectl delete job -n trove artifact-cleanup-manual
```

A successful run logs one line each for artifacts, export attempts and derived artifacts, with no failed deletions.

## Backups

With bounded recovery, the [infrastructure overlay](infrastructure/aws/backup.yaml) backs up both database clusters and the artifacts to the backup bucket from the `backup_bucket` output.

Set `recovery_policy` in `terraform/aws` to choose the application recovery configuration.
The default is `{ mode = "bounded", window_days = 14 }`.
`window_days` records the intended recovery window. It neither expires objects nor guarantees a usable restore point.
Dev alone supports `{ mode = "disposable" }`, which omits the database backup schedules, WAL archiving, the artifact backup CronJob and the backup alert.
Use this setting for isolated development fixtures.
Changing the mode keeps the backup bucket, its versioning and key resources in place.
Changing the window or switching to disposable mode preserves all earlier histories.
The backup bucket lifecycle aborts incomplete multipart uploads after seven days. Complete uploads before that deadline.
Completed versions and delete markers have no automatic expiry. The ObjectStore omits `retentionPolicy`.

Recovery policy changes and ordinary bounded plans for an existing open runtime check the backup bucket, versioning, lifecycle, replication absence, bucket policy and three backup roles. The infrastructure verifier uses the reviewed plan. The cluster verifier uses the applied infrastructure state. Both record hashes and repeat the reads before apply. Initial infrastructure creation needs no existing bucket or writers.

In bounded mode the cluster and deployment checks read the ObjectStore, both database archive targets and their ServiceAccounts twice. Each Cluster template and its ServiceAccount must identify the same applied backup role. A changed identity, unexpected configuration or incomplete read blocks verification. These observations do not establish archive completeness or restore readiness.

**Existing environments.** Inventory legacy versions and markers separately. Earlier expiration or deletion may already have removed dependencies.
The [plan verifier](tools/verify_aws_runtime_plan.py) accepts the legacy transition for offline review only. Ordinary plans reject it.
Review an isolated in-place replacement of the two legacy rules with the upload rule at `aws_s3_bucket_lifecycle_configuration.backups`, the bucket policy update and the two database role policy updates. Keep runtime access open and unchanged.
Transition apply is disabled. It requires verified prerequisites, a separate guarded execution path and explicit owner approval. Verify the effective rules, versioning and denies before reconciling the ObjectStore. Check the pinned plugin's retention behavior, archive writes, reads and aborts. Run a [restore check](#restore-check) afterwards.

The [artifact evidence reader](tools/recovery_artifacts.py) collects required
`stored_artifacts` rows and reconciles them in both directions with accepted
consents, publications, task completions and clinical recording attachments.
The query runs in a read-only PostgreSQL transaction. It checks custody and
content identity against the domain references and derives the logical keys
from the registry. Staging, ready and discarding rows without accepted references,
unpublished export attempts and rebuildable derived caches are outside this
retained closure. A publication candidate or recording upload receipt alone
does not create an accepted reference.

The snapshot refuses more than 10,000 registry rows or 10,000 accepted
references, more than 64 MiB of task or recording source evidence per domain,
or more than 8 MiB of projected rows. Individual task receipts, sessions and
occurrences are limited to 64 KiB and published task plans to 1 MiB. The SQL
has a 60-second statement timeout.
No truncated result is a valid closure. The operator's SQL adapter must suppress
raw query diagnostics and keep the private result in memory.

Task references also bind the stored receipt to its confirmed session, accepted
consent, occurrence, published instrument and questionnaire digest. The subject
identifier comes from the recovered study and enrollment UUIDs. Consent,
publication and task artifacts have one accepted reference each. Recording
artifacts can be retained by multiple compatible clinical attachments.

Recording evidence supports the two HealthKit CSV recording formats (workout
route and heartbeat series). It checks the canonical v1 declaration, encoding,
source and stored sizes/digests, committed transfer receipt, participant/source,
measurement period and decoding evidence against the admitted DocumentReference
and its SHA-256-verified event. The declaration must select exactly the event
consents naming that recording output. The admitted document must use the pinned
registry's `text/csv` media type and an unambiguous HealthKit source extension.
Formats requiring the SensorKit, provider or clinical-document catalogs are
refused until their authoritative validators are
integrated. For compressed recordings, the exact backup readback verifies the
stored representation. Independent source decompression, CSV parsing and row
bound verification are part of application-level recovery qualification. The
SQL can check declared/retained bounds and the FHIR attachment hash, but cannot
rederive every decoded row bound from the stored bytes.

The query also checks all source relations for persistence, inheritance and
row-level security before reading any application rows, under read-only snapshot
settings and a catalog-only `pg_catalog` search path. It refuses databases that
contain completed `study_export_files` records.

The pinned CloudNativePG 1.30.1 (chart 0.29.1) still accepts the built-in `barmanObjectStore` backup, which is deprecated since 1.26 and which the CloudNativePG documentation announces for removal in 1.32.0.
It runs the Barman Cloud tools of the PostgreSQL image, and the pinned minimal PostgreSQL images do not contain them.
The clusters therefore use the [Barman Cloud plugin](https://cloudnative-pg.io/plugin-barman-cloud/), installed by the [`barman-cloud-plugin` Application](argocd-apps/aws/barman-cloud-plugin.yaml) from chart 0.9.0 (plugin 0.16.0) next to the operator in `cnpg-system`.
The plugin requires CloudNativePG 1.30 or later and cert-manager, which issues the certificates between the operator and the plugin.
It adds a sidecar with the Barman Cloud tools to each database pod; the `infrastructure` Application waits for it in a later sync wave.

| What | Schedule | Where in the backup bucket | Retention |
| --- | --- | --- | --- |
| WAL of `trove-db` and `keycloak-db` | Continuously, at least every five minutes while the database writes | `databases/SERVER/wals/` | No automatic deletion |
| Base backups of both clusters | Daily at 03:00 (`trove-db`) and 03:15 UTC (`keycloak-db`), and once when the cluster is created | `databases/SERVER/base/` | No automatic deletion |
| Artifacts | Daily at 04:00 UTC | `artifacts/` | No automatic deletion |
| Version IDs and staging labels of the source identity keyring | Daily at 04:00 UTC, before the copy | `keyring-versions/TIME.json` | No automatic deletion |

`SERVER` is `trove-db-GENERATION` or `keycloak-db-GENERATION` with the generation described under [Archive Generations](#archive-generations).
Each cluster's service account carries its own role, which can use only the prefixes that start with its cluster name and has no access to the artifact bucket.
The CronJob `trove-artifact-backup` runs `aws s3 sync` with a role that only reads the artifact bucket and adds objects under `artifacts/` and `keyring-versions/`.
It copies artifacts to the versioned backup bucket without deleting earlier copies.
S3 replication and AWS Backup need versioning on the artifact bucket, which the server refuses, so the copy is a job.
The NetworkPolicy `allow-backup-to-aws-storage` lets the database pods and the job reach the S3 and STS interface endpoints, and `allow-artifact-backup-to-secrets-manager` lets the job reach the Secrets Manager endpoint.

The CronJob `trove-backup-alert` checks the backups every day at 06:00 UTC, after the artifact copy.
It sends one message to the topic `trove-ENVIRONMENT-spend-reports` of the [account stack](#budget-controls), whose subscriber is the alert address, when the newest base backup of `trove-db` or `keycloak-db` failed, when one of them has no base backup that ended in the last 26 hours and none that started within that time still runs, or when the newest Job of `trove-artifact-backup` failed.
Like the runtime observer below, it counts only backups that name the Cluster, use the `plugin` method, name the Barman Cloud plugin without further parameters and were created after the live Cluster, and it judges them by their phases. It ignores archive generation labels and the limits on future and out-of-order times below. It sends a message as well when it cannot list the Backups, Clusters or Jobs in `trove`, which is all that its Kubernetes role allows.
Its AWS role may only publish to that topic, which it reaches through the NAT gateway. `allow-backup-alert-egress` admits the STS interface endpoint and public addresses on port 443.
The job fails, and is tried again, only when the message cannot be sent. A healthy check sends nothing.
The permission boundary of the account stack lets roles publish to that topic and do nothing else with it. In an account whose stack has no boundary statement `PublishReports`, the message is refused until an account administrator runs `setup-account.sh` again as under [Account Setup](#account-setup).

List the base backups and run a backup or a copy outside the schedule:

```bash
kubectl get backups -n trove
kubectl create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  generateName: trove-db-manual-
  namespace: trove
spec:
  cluster:
    name: trove-db
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
kubectl create job -n trove --from=cronjob/trove-artifact-backup artifact-backup-manual
```

Read the log of the copy, and delete its job once `kubectl get job` reports it as complete. Another job of that name can only be created afterwards:

```bash
kubectl get job -n trove artifact-backup-manual
kubectl logs -n trove job/artifact-backup-manual
kubectl delete job -n trove artifact-backup-manual
```

A [reset](#development-database-reset) stops while a backup job runs and accepts a finished one. Of the database backups, it accepts only those in `completed` or `failed`, because a backup in any other phase, also one that counts as failed below, can still write. Its refusal names the Backup, its database and its phase. A Backup can stay in another phase, for example one of a `trove-db` that a reset deleted, or one with a phase such as `invalid backup definition`. It then blocks every later reset until it is deleted. Inspect it and note its UID. Delete it, after approval, only when it can no longer write: its Cluster no longer exists, or the log of the operator shows that the backup ended. The deletion names the UID, so the API server refuses another object of the same name:

```bash
kubectl get backups.postgresql.cnpg.io -n trove NAME -o yaml
BACKUP_UID=UID_FROM_THE_OUTPUT
printf '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"%s"}}' "$BACKUP_UID" |
  kubectl delete --raw /apis/postgresql.cnpg.io/v1/namespaces/trove/backups/NAME --filename -
kubectl get backups.postgresql.cnpg.io -n trove NAME -o jsonpath='{.metadata.uid} {.metadata.deletionTimestamp}'
```

The bucket policy denies object and version deletion to every principal but the provisioning role, so the database workloads cannot remove archived objects. When the last command still shows the UID with a `deletionTimestamp`, a finalizer holds the Backup. Do not remove the finalizer. Stop and report it.

A cluster whose WAL archiving fails reports it in its `ContinuousArchiving` condition, and its WAL then accumulates on its volume until the volume is full.
A database pod that cannot reach the Kubernetes API cannot update the condition, so `pg_stat_archiver` in the database is the reliable source.
Argo CD reports a Cluster as Degraded while its `ContinuousArchiving` condition is false or its `LastBackupSucceeded` condition names a failed backup, which makes `infrastructure` and `root-aws` Degraded.
A sync of `infrastructure` then stops after the wave of the Cluster, so `root-aws` does not reach `apps`, and the deployment check refuses. Working archiving and a completed base backup end the state. Without a manual `Backup`, the condition of a failed backup stays until the next scheduled backup succeeds.

The cluster and deployment checks of the [runtime observer](tools/check_aws_environment_runtime.py) refuse, for each database:

- a `ContinuousArchiving` condition that is not true, or a failure in `pg_stat_archiver` that is newer than the last success. The age of the last archived WAL is not checked, because a database without writes archives none;
- a data volume that is 80 percent full or more, as `df` reports it in the primary. The volume also holds the WAL;
- once the descriptor has `activation_evidence`, base backups that fail the rule below.

A `Backup` counts only when it names the Cluster, uses the `plugin` method and names the Barman Cloud plugin without further parameters, because a backup with another method or other parameters does not reach the archive. It must also have been created after the live Cluster. Backups outlive a deleted Cluster, so those of an earlier Cluster with the same name count for nothing, also not for the generation label below.

A `Backup` with the label `troveplatform.org/archive-generation` counts only for that generation. A reset or a restore starts the first base backup of a new generation with that label. Once it exists, only that backup and later ones count, because a kept Cluster wrote the earlier ones to the archive of its earlier generation. The activation record of a reset or restore has the data authority mode `retained-restored`, and its databases need that labelled backup.

A backup without a phase, or in `pending`, `started`, `running` or `finalizing`, still runs. Every phase but these and `completed` is a failure, also `walArchivingFailing`, which the operator can still leave. The observer, the reset and recovery judge the health of backups by these phases.

Of the backups that count, the newest must not have failed, and one must have completed in the last 26 hours. Backups created in the same second are all newest, so a failure among them counts. A completed backup from the last 26 hours is enough while a newer one runs. A creation or end time more than five minutes in the future, or an end more than five minutes before the creation, stops the check of the observer and of recovery. The finishing reset checks only the creation time and the phase of its backups. The five minutes allow for the difference between the operator's clock and the cluster's.

The tools apply these rules as follows:

- The observer checks the base backups in the `cluster` stage with activation evidence and in the `deployment` stage. The closed and internal states of a first setup, a reset and a rebuild come before the first base backup of the new databases has ended. When no backup completed in the last 26 hours and the newest one started within that time and still runs, the observer waits for it, before an apply as well as after it.
- When the `cluster` stage with activation evidence finishes an interrupted apply, setup runs the observer's archive inspection of both databases again right before the remaining apply: archiving, volume usage and base backups. The archive identity must match the approval. While a base backup runs without a recent completed one, the command stops without waiting. Repeat it once the backup has ended.
- The reset starts the labelled base backups of the new generation and keeps one of the live Cluster that has not failed. It does not check their age. When a labelled backup belongs to an earlier Cluster with the same name, the database was replaced after its base backup started. The replacement cannot archive into the generation, so the reset or restore stops and cannot continue in place. It deletes nothing further; stop and report it.
- After a reset or a restore, `recover_aws_environment.py verify` waits up to `--wait-seconds` for a completed labelled base backup of both databases, then applies the rule above to all of their backups. It judges both databases by one list of the Backups in each round. The limit counts from the first round, after the other checks of verify. While a backup runs, the next round starts 15 seconds later; when the limit comes first, verify stops at the limit without another round. The Kubernetes requests of a round have no limit of their own, so a round can end after the limit. When every labelled backup of a database has failed, repeat the finishing reset or restore, which starts another. Before the first activation, verify instead checks that both databases are empty and waits for no backup.
- `recover open` checks again, without waiting, that both databases are the ones that verify recorded and that their backups pass these rules. It does so right before it starts the consumers, after the wait for earlier access tokens, and when it continues an interrupted release.

Check both clusters after every change to them:

```bash
kubectl get cluster -n trove trove-db keycloak-db \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="ContinuousArchiving")].status}{" "}{.status.conditions[?(@.type=="LastBackupSucceeded")].reason}{"\n"}{end}'
for cluster in trove-db keycloak-db; do
  kubectl exec -n trove "$(kubectl get pod -n trove -l cnpg.io/cluster=$cluster,cnpg.io/instanceRole=primary -o name)" \
    -c postgres -- df -h /var/lib/postgresql/data
done
```

### Full WAL Volume

When archiving fails for long enough, the WAL fills the data volume and PostgreSQL stops. The `trove-ebs` StorageClass allows the volumes to grow while they are in use. To recover a database:

1. Name the affected Cluster and its database, find its primary instance, whose claim has the same name, and read the claim's current capacity:

   ```bash
   CLUSTER=keycloak-db DATABASE=keycloak   # or CLUSTER=trove-db DATABASE=trove
   PRIMARY="$(kubectl get cluster -n trove "$CLUSTER" -o jsonpath='{.status.currentPrimary}')"
   kubectl get pvc -n trove "${PRIMARY:?}" -o jsonpath='{.status.capacity.storage}{"\n"}'
   ```

2. Find and fix the cause of the archiving failure in the log of the plugin sidecar, for example a NetworkPolicy or the backup role:

   ```bash
   kubectl logs -n trove "$PRIMARY" -c plugin-barman-cloud --tail 50
   ```

3. Choose a size larger than the current capacity and get it approved. EBS changes a volume at most once in six hours, so choose it with margin. Grow the claim and repeat the second command until it shows the new size:

   ```bash
   SIZE=40Gi   # the approved size, larger than the current capacity
   kubectl patch pvc -n trove "$PRIMARY" --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"$SIZE\"}}}}"
   kubectl get pvc -n trove "$PRIMARY" -o jsonpath='{.status.capacity.storage}{"\n"}'
   ```

4. Once the capacity shows the new size, PostgreSQL starts again. Wait until the cluster is healthy and the archiver has caught up: `last_failed_time` is empty or older than `last_archived_time`, and the check commands above show `True` for archiving.

   ```bash
   kubectl exec -n trove "$PRIMARY" -c postgres -- psql -U postgres -d "$DATABASE" -At \
     -c "select archived_count, last_archived_time, failed_count, last_failed_time from pg_stat_archiver"
   ```

5. Take a base backup of the Cluster and wait until `kubectl get backup -n trove` shows it `completed`. Until then a restore depends on the WAL since the last base backup.

   ```bash
   kubectl create -f - <<EOF
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata:
     generateName: $CLUSTER-manual-
     namespace: trove
   spec:
     cluster:
       name: $CLUSTER
     method: plugin
     pluginConfiguration:
       name: barman-cloud.cloudnative-pg.io
   EOF
   ```

6. Set the new size or more for the Cluster in the infrastructure overlay, such as [`infrastructure/aws-dev`](infrastructure/aws-dev/kustomization.yaml), and deploy it. A volume does not shrink, and an instance that is created again gets the configured size.

### Source Identity Keyring

A restore needs the version of the `source-identity-keyring` secret that holds the keys of the restored data.
The keyring is not append-only: it holds one to eight keys, and `rewrap` seals an envelope again under the current key, after which an older key can be removed ([`SourceIdentityKeyring.swift`](../TroveServer/Sources/TroveServer/Modules/Source/SourceIdentityKeyring.swift), `init` and `rewrap`).
The artifact copy job therefore records, daily before it copies, the secret's version IDs and their staging labels, never its value, from `secretsmanager:DescribeSecret` on that one secret.
The record shows which version was current at a time. Before a restore, compare it with the current version, because a restored database can hold envelopes that a removed key sealed.
Keep a key in the keyring as long as an archive that may be restored was written with it. Secrets Manager can remove a version without a staging label, so an earlier version is no substitute for the key.

The keyring is not copied to the backup bucket.
OpenTofu protects its secret container from destruction. Retained data also depends on preserving the required secret versions.
Approved retirement must account for every dependent backup before deleting keys. The dev deletion window is zero days.
Production also needs an escrow copy of the keyring outside this deployment.

### Restore Check

A restore check starts fresh clusters from the backups, here `trove-db-restore` and `keycloak-db-restore` next to the running clusters.
Each copies the specification of its source cluster, recovers from the source's base backup and WAL, and archives nothing itself.
It uses the source cluster's service account, so it reads the backups with the source's role. The check shows that the plugin can recover both archives:

```bash
for cluster in trove-db keycloak-db; do
  kubectl get cluster -n trove "$cluster" -o json | jq --arg cluster "$cluster" '(.spec.plugins[0].parameters.serverName // $cluster) as $server | {
    apiVersion, kind,
    metadata: {name: ($cluster + "-restore"), namespace: "trove"},
    spec: (.spec | del(.plugins, .serviceAccountTemplate, .bootstrap) + {
      serviceAccountName: $cluster,
      bootstrap: {recovery: {source: "origin"}},
      externalClusters: [{name: "origin", plugin: {name: "barman-cloud.cloudnative-pg.io",
        parameters: {barmanObjectName: "trove-backup", serverName: $server}}}]
    })
  }' | kubectl apply -f -
done
kubectl wait -n trove --for=condition=Ready cluster/trove-db-restore cluster/keycloak-db-restore --timeout=30m
```

To recover to an earlier time, add `recoveryTarget: {targetTime: "2026-12-01T10:00:00Z"}` to `bootstrap.recovery`.
The server and Keycloak keep using `trove-db` and `keycloak-db`; the NetworkPolicies do not admit them to the restored clusters.
The restored clusters' volumes are kept like all `trove-ebs` volumes.
After the check, note the volumes of the two restore clusters, remove the clusters, and delete each of their PersistentVolumes and, once it is `available`, its EBS volume:

```bash
kubectl get persistentvolume -o custom-columns=NAME:.metadata.name,CLAIM:.spec.claimRef.name,VOLUME:.spec.csi.volumeHandle |
  grep -E ' (trove|keycloak)-db-restore-'
kubectl delete cluster -n trove trove-db-restore keycloak-db-restore
kubectl delete persistentvolume PV_NAME
aws ec2 describe-volumes --region "$REGION" --volume-ids VOLUME_ID --query 'Volumes[].State' --output text
aws ec2 delete-volume --region "$REGION" --volume-id VOLUME_ID
```

### Archive Generations

Bounded recovery requires a named archive generation: one lowercase UUID in `site.archive_generation` of the descriptor and in the `archive_generation` output of `terraform/aws`. Disposable recovery has none. The generation names the archives `trove-db-GENERATION` and `keycloak-db-GENERATION`, and it is the value `TROVE_DATABASE_GENERATION` in `trove-server-config`. The server and the artifact cleanup start only when the row in the table `database_generation` of the Trove database equals that value.

Three states of a site follow from the last cluster stage:

| State | What runs |
| --- | --- |
| Closed | The databases. No Keycloak, server configuration or public route. |
| Internal | Also Keycloak, the web client and the server configuration. The server has zero replicas, the artifact cleanup is suspended, and Traefik and its load balancer are absent. |
| Public | Everything. |

The first setup, the end of a reset and the restore of a rebuilt runtime use the internal state for `reconcile` and `verify`. The plan verifier refuses to open public access from [`tofu-operator.sh`](aws/account/tofu-operator.sh); only the `cluster` stage of the setup command opens it, after it compared the live databases with the activation record. The variable file of a public site holds `certificate_serving_ready = true` and `public_access = true`. The verifier refuses a plan that stops the consumers of a running site, for example because one of them is missing in the variable file. To close a site on purpose, set them to `false` and pass `--close-public-access` before both `plan` and `apply`, as in [Runtime Rebuild](#runtime-rebuild), step 1.

An operator chooses the UUID, for example with `uuidgen | tr A-F a-f`. These steps put it into effect:

| Step | Effect |
| --- | --- |
| Infrastructure stage | Records the generation as the `archive_generation` output. It changes no resource. |
| Cluster stage | Renders the archive names and `TROVE_DATABASE_GENERATION` into the root Application. It refuses a generation that the infrastructure stage has not recorded, and a change while automated sync of the root is on. |
| `recover_aws_environment.py reconcile` | Writes the generation into the Trove database with `TroveServer restore reconcile`. Nothing else writes it. |

A [first setup](#planning-and-applying), a [reset](#development-database-reset) and a [restore](#replacing-a-cluster) each take a generation of their own, and no archive is ever written by two databases. The setup command does not change the infrastructure of an active runtime. For a reset or a restore, set the generation in the variable files of both roots and in the descriptor, and apply both stages with `infra` and `cluster` of the [operator shell](#operator-shell).

In a first setup, run `verify` in the closed state, after the last certificate stage. It proves that the databases are empty, which nothing can prove any more once Keycloak has started and created its tables. Set `database_evidence` in the descriptor to the path and SHA-256 that it prints; without it the setup command stops before the `cluster` stage of a closed site. Then run the `cluster` stage without activation evidence and `reconcile` in the internal state. Write the activation record and run the `cluster` stage again. `reconcile` stops the server and the artifact cleanup, holds automated sync for its duration and starts again what ran before. Give both commands the same records directory, and use another one for every generation. `reconcile` requires the record of the empty databases that `verify` wrote there. In the [operator shell](#operator-shell), which defines `recover`:

```bash
RECORDS="$OPERATOR_DIR/records-$(output -raw archive_generation)"
install -d -m 700 "$RECORDS"
recover verify
recover reconcile
```

`reconcile` writes one `restore.reconciled` audit event per generation into the Trove database. The event names the role session that AWS reports for the operator's credentials, `arn:aws:sts::ACCOUNT:assumed-role/ROLE/SESSION`, and the SHA-256 digests of the records of the procedure: those of `close`, `restore` and the sign-in steps after a restore, the inventory record after a reset, or the record of the empty databases in a first setup. It keeps a copy of each as `audited-NAME-DIGEST.json` in the records directory, because a repeated step replaces the original. The records of the steps name the session that ran the step, `reset.json` names the one that recorded the deletion, and `data-authority.json` names none. The event names the operator identity of the environment, which every operator uses, and no person. The caller chooses the session name; [`aws-operator.sh`](aws/account/aws-operator.sh) uses the name of the environment's operator user. The `AssumeRole` record in CloudTrail is the evidence of which access key opened the session. Retain the records directory for as long as the audit history.

The commands require open runtime access and a Python environment with PyYAML. With disposable recovery a first setup needs only `verify`, and `RECORDS` is any new directory, because there is no generation.

The read-only [recovery inventory](tools/recovery_inventory.py) checks the archive names of a generation in `dev` while the runtime is stopped and fenced. In every environment, step 6 of [Runtime Rebuild](#runtime-rebuild) makes the same check. Run it in the operator shell:

```sh
./aws-operator.sh python3 -B ../../tools/recovery_inventory.py --environment dev \
  --bucket "$(output -raw backup_bucket)" --expected-account "$ACCOUNT" \
  --cluster-data-dir "$OPERATOR_DIR/data-aws-cluster" --fresh-archive-generation "${ARCHIVE_GENERATION:?}"
```

It fails when a prefix holds an object, version, delete marker or upload, when a listing is incomplete, or when the runtime state or the bucket policies differ from the fenced configuration.

### Replacing a Cluster

A restore recovers a lost database to the end of its archive. When a volume is lost, the restored database lacks the last changes that were not archived yet. With working archiving this is up to about five minutes, because PostgreSQL closes a WAL segment at least that often while it writes. The loss of a node loses nothing, because the volume remains. The database that is not restored has no base backup under its new archive name until the restore has taken one, and losing its volume in that time requires a restore from its earlier archive.

[`recover_aws_environment.py`](tools/recover_aws_environment.py) performs the steps with the `recover` function of the [operator shell](#operator-shell). Set `RECORDS` to a new private directory for the new generation. Each step can be repeated after an interruption, and the tool deletes no archive and no backup. Automated sync stays off from `close` to `open`, and [`set_aws_revision.py`](tools/set_aws_revision.py) refuses a deployment in that time.

1. Set a new `archive_generation` and apply the infrastructure stage.
2. Run `recover close --cluster trove-db`, `keycloak-db` or `both` with the lost databases. It holds automated sync, stops the server and the artifact cleanup, waits until none of their pods is left and configures the new generation, which no database holds. It refuses when a lost database has no completed base backup, and when the other database does not archive its WAL, which is also the state of an empty replacement of a lost database. For `keycloak-db` it records which accounts exist and which are disabled, then stops Keycloak. When Keycloak does not answer and no record exists, the step requires `--without-sign-in-record`. When either database came from an earlier restore, add `--previous-records` with the records directory of the generation that the databases archive under. When these records are lost, or that generation came from a reset, leave the option out and repeat the step with the printed `--confirm TOKEN`, which accepts that nothing proves the earlier recovery complete.
3. Run `recover restore`. When a remnant of a lost database exists, the step prints the Cluster, its claims and volumes with their identifiers and stops. After review, repeat it with the printed `--confirm TOKEN`. The tool then deletes the Cluster and the claims, creates the database from the end of its earlier archive, checks the [end of the recovery](#end-of-a-recovery), moves the other database to its new archive name and starts a base backup of both. The volumes remain. Remove them individually after the restore is verified.
4. Set `recovery_bootstrap` in the cluster variables and in the descriptor and apply the cluster stage. `clusters` names the restored databases, and `source_archive_generation` is the generation that they were restored from, absent for archives named after the cluster alone. The root Application then renders the databases as they are. Keep the value until a later reset or restore replaces these databases. While `close` holds sync, the root and `infrastructure` are out of sync. With an active certificate, the stage accepts this only when `recovery_bootstrap` is set and the last completed sync of both Applications deployed the candidate.

   ```json
   {"clusters": ["trove-db"], "source_archive_generation": "EARLIER_GENERATION"}
   ```

5. After a restore of `keycloak-db`, run `recover sign-in-reset`. It starts Keycloak, signs in to it inside its pod over HTTPS with the public hostname and its certificate, ends every session and token of both realms, deletes the accounts that are absent from the record and disables the recorded disabled ones. An account that was created after the record, or whose creation time is unknown, stays and is listed in the step's record. A disabled account that the restored database lacks is listed in the step's record; a later sign-in through the identity provider would create it enabled. A record that was taken from an empty replacement of the lost database is refused; the step then requires `--without-sign-in-record`. Without a record the accounts need a review by hand.
6. Run `recover reconcile`. It erases the open authoring jobs, settles the open inference reservations and writes the generation.
7. Run `recover verify`. It checks the generation, the sessions of a restored Keycloak, WAL archiving, the [base backups](#backups) of both databases, the rendered root and the [end of each recovery](#end-of-a-recovery), and writes the data authority record. Repeat it while a base backup still runs.
8. Run `recover open`. After a sign-in reset it waits until every earlier access token has expired. It checks again that both databases are the verified ones and that their base backups pass, starts the server and the artifact cleanup and releases automated sync.
9. Record the lost interval, and update the [activation record](#reviewed-authority-records) with the new generation and data authority record before the next setup stage.

A restored database that is lost later does not come back from its old recovery point. Argo CD creates its Cluster again with the same recovery bootstrap, and the restore hook of the Barman Cloud plugin refuses that recovery because the archive of the generation is no longer empty, so Keycloak and the server find no database until the next restore. The annotation `cnpg.io/skipEmptyWalArchiveCheck` would turn this check off, and `verify` refuses a Cluster that has it.

#### End of a Recovery

PostgreSQL takes a WAL segment that it cannot fetch as the end of the archive. A missing segment or a failed download therefore ends a recovery early without an error. `restore` and `verify` read the timeline history of the restored database, which holds the position where the recovery ended, and compare it with the object names in the earlier archive:

- The recovery must have followed the newest timeline of the archive and must not have stopped at a target. The tool also stops when the history cannot be read or the archive holds an unknown object name. No confirmation overrides these refusals.
- When the archive holds complete segments beyond the position, the tool prints the position with the number of these files and the first and last one, and stops. They are changes that the database lacks. Find the cause, then [repeat the recovery](#repeating-a-refused-recovery). Only when the files cannot be recovered, give their changes up with the printed `--confirm TOKEN`; `restore` and `verify` each require it.

The data authority record holds the position, the timeline, whether its archive ended there, the number, first and last name and digest of accepted later files, and the time of the last transaction when the log showed one.

The check has these limits. It cannot detect WAL that was never archived. A gap directly before the end of the archive, with no later segment, and an invalid record in the newest segment look like a normal end. It does not see files that reach the archive after `verify`.

#### Repeating a Restore

| State | Next step |
| --- | --- |
| The recovery Job failed or `restore` was interrupted. | Repeat `restore`. The tool prints a failed attempt for another confirmation. |
| `restore` or `verify` refused the end of the recovery, and `open` has not run. | Repeat the recovery as described below. |
| `reconcile` failed, or the last database operator Job had failed before `close`. | Correct the cause and repeat `reconcile`. After `close` it runs the operator Job again itself. When it refuses because that Job has failed, before it stopped anything, start a sync of `apps` first, for example with `argocd app sync apps`, because Argo CD does not repeat a failed sync of the same source. |
| A database was lost before `open`, after `restore` completed and accepted the end, and both databases have a completed base backup in the new generation. | Start a new restore of both databases with another new generation. |
| A database that this restore did not recover was lost before `open`, and `restore` did not complete, the end was refused, or either database has no completed base backup in the new generation. | Repeat the recovery with `--cluster both` and the records of that generation. |
| A database that this restore recovered was replaced before `open`, and `restore` did not complete, the end was refused, or either database has no completed base backup in the new generation. | Stop and report it. The repeat and `restore` refuse the replacement and delete nothing further. |
| A database was lost after `open`. | Start a new restore with another new generation. |
| A rebuilt runtime created the refused databases. | Rebuild it again with another new generation and the same source generation. |

#### Repeating a Refused Recovery

A refused database already archives under its generation, so its archive can be neither the source nor the target of another recovery. The repeat creates all databases of that restore again from their original archives. It deletes no archive.

1. Correct the cause, set another new `archive_generation` and apply the infrastructure stage.
2. Create a new records directory and run `close` with the directory of the refused generation. It prints the databases, their sources and the Keycloak changes that the repeat discards. After review, repeat it with the printed token:

   ```bash
   REFUSED="$RECORDS" RECORDS="${NEW_RECORDS:?}"
   install -d -m 700 "$RECORDS"
   recover close --cluster trove-db --repeat "$REFUSED"
   recover close --cluster trove-db --repeat "$REFUSED" --confirm TOKEN
   ```

   `--cluster` names at least the same databases as before. Name `both` when the other database was lost since then; the confirmation shows it as added. It is restored from the same generation as the others, because the site has one source generation, and loses the changes that it archived later. The step takes over the earlier sign-in record; without one, `keycloak-db` requires `--without-sign-in-record`.
3. Continue with step 3 of [the restore](#replacing-a-cluster). `source_archive_generation` stays the generation of the original archives.

Artifacts keep their own bucket and are not part of this procedure. A restored database can lack the row of an artifact that was stored after its recovery point.

### Selective Repair

To repair individual rows, a side cluster holds the Trove database at an earlier time. It archives nothing, no workload connects to it and the serving databases do not change. It reads the archives with the role `trove-db-side-restore`, which can read only the objects under `databases/trove-db`. It can also list the names, sizes and times of all objects in the backup bucket, but not their contents, because IAM authorizes the `HeadBucket` request that Barman sends first like a listing without a prefix.

```bash
recover side-restore --target 2026-12-01T10:00:00Z
kubectl exec -it -n trove trove-db-side-1 -c postgres -- psql trove
```

Compare the rows, and run the reviewed SQL statements on `trove-db` by hand. Then remove the side cluster with its volume. The first command prints the exact targets and the confirmation token:

```bash
recover side-restore --remove
recover side-restore --remove --confirm TOKEN
```

The cluster checks refuse an additional database, so remove the side cluster before the next setup stage.

## Argo CD and Site Values

The [cluster configuration](terraform/aws-cluster) installs Argo CD with the chart version pinned in [the bootstrap script](tools/setup.py), the [shared](bootstrap/helm-values/base.yaml) and [AWS](bootstrap/helm-values/aws.yaml) values, the [`trove` project](argocd-apps/aws/project.yaml) and the [`root-aws` Application](argocd-apps/aws/root-app.yaml) with automated sync.
The project admits this repository and the pinned chart repositories as sources, the platform's namespaces as destinations and the cluster-scoped kinds the charts and overlays install; the root and every child Application belong to it.
The root also empties the `default` project, which Argo CD creates with every source and destination allowed, so an Application outside the `trove` project cannot synchronize.
The projects guard against mistakes; they do not confine the manifests of the deployed commit, which can change Argo CD's own configuration in the `argocd` namespace, and the publication approval of a candidate controls what is deployed.
An Application is healthy only after its children are synchronized and healthy. The closed root stages the suspended publisher and independent infrastructure. Once consumers are enabled, their health requires the application secrets, serving certificate and published images.
The AWS health check for the CloudNativePG `Database` waits for the database extension before the schema Job runs.

The committed AWS overlays hold placeholders for every account-specific value.
The cluster configuration reads the values from the outputs of the infrastructure configuration's state and writes them into the root's `spec.source.kustomize.patches`, rendered from [`site-patches.yaml.tftpl`](terraform/aws-cluster/site-patches.yaml.tftpl): hostname, region, hosted zone, VPC, cluster name, role ARNs, buckets, subnets and Elastic IP allocations, the NetworkPolicy addresses and the overlay paths.
The variable `overlay` selects `aws-dev`, the development sizing, or `aws`.
The variable `identity_provider` adds sign-in through an identity provider, as described under [Identity Provider](#identity-provider), the variable `team_invitation_domains` lists the email domains of [team invitations](#team-invitations), and the variable `inference_provider` adds the deployment's [inference provider](#inference-provider).
The variable `staging_certificate` must match the environment, as described under [Certificate Issuer](#certificate-issuer).

After [provisioning](#provisioning), use the `argocd` stage under [Operator Environment Setup](#operator-environment-setup)
to establish the Helm release and persisted initial revision, then use
`cluster-closed`, `candidate-staging`, certificate registration and private
issuance stages. The `cluster` stage starts the consumers without public access
after the serving checks, and opens public access only after the data authority
checks. The setup descriptor
supplies the cluster backend and site variables and the isolated Kubernetes
configuration.

The initial closed root has no deployment annotations. The overlay supplies placeholders. The approved
`candidate-staging` stage sets the revision and image digests while consumers
remain closed. Verify synchronization before certificate registration.

`make validate` renders the overlays locally, and `python3 tools/render_charts.py argocd-apps/aws DIRECTORY` renders their charts the way Argo CD does.
The [deployment tests](tools/tests/test_deployment.py) render the root with test site values and annotations and then each child, and fail on any remaining placeholder.

When infrastructure outputs change, review a refresh-only plan and the resulting
cluster plan. Verify the existing deployment revision and digests are preserved.
Follow [Budget Controls](#budget-controls) and [Runtime Rebuild](#runtime-rebuild)
for a suspended or fenced runtime.

## Identity Provider

Participants sign in to the Keycloak realm `trove` with local accounts, registration and password reset.
Researchers and platform administrators sign in to the realm `trove-researchers`, which the dashboard (`trove-web`), the researcher tools (`trove-cli`, `trove-draft-editor`) and the server's own client use; the [realm import](README.md#realm-import) describes both.
Researchers can sign in through one OpenID Connect identity provider of the deployment's institution.
Without the variable `identity_provider` of the [cluster configuration](terraform/aws-cluster/variables.tf), the researcher realm holds local accounts that an operator creates in the Keycloak console.

With the variable, the root adds the [identity provider component](infrastructure/components/identity-provider) to the infrastructure, and the researcher realm works as follows:

- Its browser sign-in flow sends every sign-in to the identity provider and has no password form, also for Keycloak's account console. The realm has no registration and no password reset, the update-password action is disabled, and Keycloak's `admin-cli` client of the realm has no password grant, so an account has no way to obtain or use a password.
- The first sign-in through the identity provider creates the account from its claims. At every sign-in, a mapper sets the Keycloak username to the value of `identity_claim`, which Keycloak stores in lowercase, without a fallback to another claim such as the email address or the subject. Researchers cannot change their username. When an account with the same username or email address exists in the researcher realm, the sign-in fails and does not link the two. The realm disables the account-linking action (`idp_link`), so a session of a local account cannot link itself to an identity of the provider either. Participant accounts are in the other realm and do not collide.
- At every sign-in, Keycloak takes the email address and, where the provider releases them, the first and last name. When the provider releases `email_verified`, Keycloak stores its value: with `email_verified: false` the address stays unverified at every sign-in, and the server then records no verified email address for that person. Without the claim, Keycloak marks the address verified when it creates the account and whenever the provider's address differs from the stored one. Account holders cannot change their email address in the account console; the provider or an operator sets it. The researcher realm does not verify email addresses itself (`verifyEmail` is off) and sends no mail, and its import disables Keycloak's verification action, which skips a verification step that an account holds from before. A sign-in never stops at a verification step.
- At each sign-in through the identity provider, a mapper sets `trove-platform-admin` when the identity claim is one of `administrators`, and removes it when the claim no longer is, also when it was granted in the Keycloak console. The provider grants no other role. The server holds team memberships and study access.

The participant realm is the same with and without the provider.
In both cases the server receives `KEYCLOAK_PLATFORM_ADMIN_ROLE=trove-platform-admin`: accounts of the researcher realm with that role administer all teams and the inference routes of the deployment. The role grants no access to studies or collected data. Without the provider, an operator assigns the role in the Keycloak console.

Authority that a provider removes upstream lasts until Keycloak next evaluates the mapper. An existing session keeps its roles in new tokens until it ends, at the latest after `ssoSessionMaxLifespan` of the realm, 24 hours. A user who does not sign in again keeps the role stored in Keycloak, which the server reads live for platform administration. An operator ends such access by removing the role in the Keycloak console and signing out the user's sessions. Disabling the account in the console also stops the queued work of that account, such as exports. Access tokens that are already issued stay valid until `accessTokenLifespan` of the realm ends, five minutes.

The realm import adds only the server's service account to the researcher realm. Local accounts of the researcher realm cannot start a new sign-in while the provider is configured, and they remain until an operator deletes them in the Keycloak console. Their sessions from before the provider continue, because the sign-in flow accepts an existing session, with the roles of the local account, until they end at the latest after 24 hours.

When adding the provider to a site that has local researcher accounts, let the `infrastructure` Application synchronize, then in the `trove-researchers` realm of the Keycloak console delete the local accounts, or sign out all sessions under Sessions. Deleting an account ends its sessions. Accounts created through the provider are new accounts: they hold no team membership or study grant of the local accounts they replace.
The administrator of Keycloak's `master` realm from `keycloak-admin-credentials` is no account of either realm.

| Attribute | Value |
| --- | --- |
| `alias` | Name of the provider in Keycloak and in its redirect address, such as `institution`. |
| `display_name` | Name that Keycloak shows for the provider. |
| `issuer` | `issuer` of the provider's discovery document at `ISSUER/.well-known/openid-configuration`. |
| `authorization_url`, `token_url`, `jwks_url`, `user_info_url` | `authorization_endpoint`, `token_endpoint`, `jwks_uri` and `userinfo_endpoint` of the discovery document. |
| `client_id` | Client identifier that the provider issued for the deployment. |
| `scopes` | Requested scopes: `openid`, `email`, and the scopes that release the identity claim. |
| `identity_claim` | Claim with the account name of a researcher, such as `preferred_username`, as described under [Account Names](#account-names). |
| `administrators` | Values of the identity claim that receive `trove-platform-admin`. |

`administrators` match the provider's value of the identity claim as exact text, including its case.
Choose for `identity_claim` a stable identifier that the institution does not reassign to another person and that the account holder cannot edit at the provider, such as an account name. A person who receives a listed value, by reassignment or by editing it, receives `trove-platform-admin` at the next sign-in.
OpenTofu refuses an incomplete or malformed `identity_provider` at planning time, including values that contain `$(` or `${` and an `identity_claim` that is one of the standard claims of OpenID Connect that describe the account holder's profile, which the account holder can often edit at the provider, such as `email`, `name`, `nickname`, `locale` or `phone_number`; `preferred_username` is allowed.

```hcl
identity_provider = {
  alias             = "institution"
  display_name      = "Example University"
  issuer            = "https://idp.example.edu"
  authorization_url = "https://idp.example.edu/oauth2/authorize"
  token_url         = "https://idp.example.edu/oauth2/token"
  jwks_url          = "https://idp.example.edu/oauth2/jwks"
  user_info_url     = "https://idp.example.edu/oauth2/userinfo"
  client_id         = "CLIENT_ID"
  scopes            = ["openid", "email", "profile"]
  identity_claim    = "preferred_username"
  administrators    = ["ACCOUNT_NAME"]
}
```

### Account Names

The value of `identity_claim` is the account name of a researcher: it becomes the Keycloak username, `administrators` lists it, and team invitations name it.
The provider must assign the claim, the account holder must not be able to change it, and the requested `scopes` must release it at every sign-in.

- Without the claim, the first sign-in of a person fails and creates no account. When the claim is missing at a later sign-in of an existing account, the sign-in succeeds and sets the account's username to an empty value. Its tokens then carry an empty `preferred_username`, so the server matches the account to no team invitation, and a second account that signs in without the claim fails, because the empty username is taken. The symptom is an account with an empty username in the researcher realm of the Keycloak console while the sign-ins of other researchers fail because the username exists. Correct the provider's release of the claim or `scopes`; the next sign-in of each such account sets its username again. Keycloak's username mapper cannot refuse a sign-in without the claim, so Trove keeps this behavior: the account keeps its team memberships, and the empty name matches no team invitation.
- When the provider renames an account, its next sign-in renames the researcher account, which keeps its team memberships and study grants. When the new name is the username of another account of the researcher realm, the sign-in fails and the account keeps its previous username until the other account is renamed or deleted. When `administrators` lists the old name, the renamed account loses `trove-platform-admin` at its next sign-in, until `administrators` lists the new name and the account signs in again.
- When the provider gives an account name to another person, the old account keeps the name until the previous holder signs in again. Until then, the new person's first sign-in fails, and the old account's sessions keep receiving tokens with that name. When the previous holder keeps using Trove under a new name, sign out the old account's sessions; its next sign-in takes the new name and releases the old one. When the previous holder does not sign in again, delete the old account in the Keycloak console, which ends its sessions. When `administrators` lists the reused name, remove it, apply, and let the `infrastructure` Application synchronize before the new person signs in, or the new person receives `trove-platform-admin`. In all cases, revoke the pending team invitations that name the reused account name, because they would match the new person.

### Team Invitations

Team invitations name one identity per invited person, as the [server](../TroveServer/README.md#teams-and-study-grants) describes.
With `identity_provider`, the server always receives `KEYCLOAK_IDENTITY_CLAIM=preferred_username`, whatever claim `identity_claim` names: the username mapper writes the value of `identity_claim` into the Keycloak username, and researcher tokens carry the username as `preferred_username`. Invitations then name these account names, which the server compares in lowercase, as Keycloak stores the username.
Pending invitations from before `identity_provider` name email addresses and match no one after it is added; revoke them and invite the account names.
Without `identity_provider`, `KEYCLOAK_IDENTITY_CLAIM` is empty, and invitations name email addresses, which match only an account whose email address is verified. Create local accounts with Email verified switched on in the Keycloak console.

The variable `team_invitation_domains` lists lowercase email domains, such as `["example.edu"]`, which the server receives as `TEAM_INVITATION_DOMAINS`. An invited value with `@` must then be in one of these domains. Without the variable, such a value must be the identity of a researcher who has signed in before.

The server reads both settings from `trove-server-config` at start. The site values also write them into the annotations `troveplatform.org/identity-claim` and `troveplatform.org/team-invitation-domains` of the server's pod template. Adding or removing `identity_provider` or changing `team_invitation_domains` therefore changes the pod template, and the synchronization of the `apps` Application replaces the server pods.

### Initial Teams

The variable `initial_teams` names teams that the server creates at start, each with the identities of its first administrators:

```hcl
initial_teams = [
  { name = "Example Lab", administrators = ["jdoe", "asmith"] },
]
```

With `identity_provider` the administrators are values of `identity_claim`; without it they are email addresses. The identity-provider module validates the list, `terraform/aws-cluster` checks its email addresses against `team_invitation_domains`, and the server checks it again at start. The server receives it as JSON in `INITIAL_TEAMS` of `trove-server-config`, and the site values write its SHA-256 digest into the annotation `troveplatform.org/initial-teams-digest` of the server's pod template, so a changed list replaces the server pods.

At start, the server creates each listed team that it has not provisioned before and invites each listed identity as administrator for 30 days, as the [server](../TroveServer/README.md#teams-and-study-grants) describes. An administrator joins at their first sign-in within that time. A team is provisioned once: removing it from the list, renaming or deleting it, or changing its administrators in the list changes nothing at later starts, and a team with the name that exists already is recorded without a change. Invite further administrators, and invite again after an invitation expired, through team administration. Every plan and start validates the whole list, so a provisioned team may be removed from it, for example before `team_invitation_domains` is narrowed.

### Registration

Register the deployment with the identity provider as a confidential client:

- Redirect address `https://HOSTNAME/auth/realms/trove-researchers/broker/ALIAS/endpoint`, with the deployment's hostname and the `alias`.
- Authorization code flow with PKCE (`S256`) and client authentication with `client_secret_basic`.
- Release of the email address and the identity claim.

Keycloak reaches the provider's endpoints over HTTPS. The NetworkPolicy `allow-keycloak-to-identity-provider-egress` admits Keycloak to public addresses on port 443.

### Client Secret

Configure the `identity` Keychain source or `retained_identity_arn` in the
[setup descriptor](#operator-environment-setup). Review and apply
`external-credentials` to initialize `identity-provider-credentials` before
cluster synchronization. A missing value blocks the infrastructure sync in wave -1.

The ExternalSecret `keycloak-identity-provider-secret` maps it into the cluster, and Keycloak reads it from the file `trove-researchers_identity-provider-client-secret` of its file vault (`KC_VAULT=file`).
The provider's settings in the researcher realm refer to it as `${vault.identity-provider-client-secret}`, so the secret does not pass through the realm import, its log or Keycloak's database, and it may contain any character.
It does not appear in the repository, the rendered manifests or the OpenTofu state.
Keycloak reads the file each time it uses the secret: a changed value applies at the next sign-in, once External Secrets and the kubelet have updated the file, without an import or a restart.
When the value later disappears from the synced Secret, Keycloak keeps running and sign-in through the provider fails.

### Access Recovery

When the provider or its settings fail, researchers cannot sign in; Keycloak's own administrator still can.

1. Sign in to `https://HOSTNAME/auth/admin/` with the username and password from `keycloak-admin-credentials`.
2. To correct the settings, change `identity_provider`, plan and apply the cluster configuration again, and let the `infrastructure` Application synchronize.
3. When a researcher's first sign-in fails because an account with the same email address or username exists in the `trove-researchers` realm, for example a local account from before the provider, check that this account belongs to the researcher. Delete it, and the next sign-in through the provider creates the researcher's account.
4. When the provider releases no identity claim for an account, or gives it a name that another account holds, follow [Account Names](#account-names).
5. To return to local accounts, remove `identity_provider` and apply. The next import removes the provider, its mappers and the flow `trove-researcher-sign-in` and sets the realm's browser flow back to Keycloak's built-in `browser`, so the researcher clients show the password form again. The flow `trove-identity-provider-first-sign-in` remains until it is deleted under Authentication in the Keycloak console; without the provider it is not used. In the `trove-researchers` realm, give each researcher a local account with a password. The server keys memberships by account, so a new account holds none of the team memberships or study grants of the account it replaces. Accounts created through the provider keep the platform administrator role that the mapper last set, and no sign-in removes it any more. Review these accounts and remove the role where it should not continue, or delete the accounts. Team invitations name email addresses again, so pending invitations that name an account name match no one; revoke them.

## Inference Provider

The variable `inference_provider` gives the [initial teams](#initial-teams) an OpenAI-compatible inference provider for hosted authoring:

```hcl
inference_provider = {
  base_url             = "https://gateway.example.edu/v1"
  model                = "gpt-example"
  data_handling_policy = "Requests and responses stay within the institution's agreement with the provider."
}
```

`base_url` is the base of the provider's Responses API, to which the server appends `/responses`.
`data_handling_policy` is the text that team members review before they approve the route.
`generation`, 1 by default, numbers the route's versions, `egress_cidrs` optionally lists the provider's address ranges, and `daily_input_tokens` and `daily_output_tokens`, 5,000,000 and 1,000,000 by default, bound the tokens that all teams send to the provider per day.
The provider needs at least one initial team.
The [inference-provider module](terraform/modules/inference-provider) validates the values and renders the route file: the route `provider` with the endpoint and model, the identifiers of the initial teams, which it derives from their names as the server does, the platform credential vault `trove-ENVIRONMENT-inference-platform` of the deployment's account, and fixed bounds of one request.
The site values add the component [`apps/components/inference-provider`](apps/components/inference-provider), put the route file, the allowance and the key's secret into the ConfigMap `trove-inference-provider`, set the operator role on the ServiceAccount `trove-database-operator`, and write the route file's SHA-256 digest into the annotation `troveplatform.org/inference-routes-digest` of the server's pod template, so a changed route replaces the server pods.

Configure the `inference` Keychain source in the [setup descriptor](#operator-environment-setup).
Review and apply `external-credentials` to initialize `inference-provider-key` before
the first provider synchronization. The key must contain 1 to 4096 printable ASCII
characters without spaces.

The operator Job runs `provision-inference` after schema initialization and before the grants, with the schema owner's login and the operator role, as the [server](../TroveServer/README.md#inference-provider) describes.
It creates the initial teams, sets the allowance, registers the route, imports the key from `inference-provider-key` into a platform credential once, assigns it to the initial teams, selects the route as the platform default when none was selected and grants the default to the initial teams.
Only that container receives the role's credentials; the annotation `eks.amazonaws.com/skip-containers` keeps them from the schema and grant containers.
The key never enters the OpenTofu state, a Kubernetes Secret, a command argument or a log; the vault holds it sealed with the inference keyring.
Rotate or revoke the credential as a platform administrator; a new value in `inference-provider-key` changes nothing, because later generations carry the active key over.
A team creates its connection and approves its policy as for any route.

Changing a value of `inference_provider` or the list of initial teams changes the route, so raise `generation` by one in the same apply; the operator Job stops on a changed route without its next generation.
The next generation gets its own platform credential with the key of the previous generation's active credential, and a platform default that the Job selected follows it.
The latest decision of an administrator stays: after an administrator revoked the credential that held the key, the next generation gets none and an administrator registers one, and a team whose latest assignment or default grant is revoked does not get it back, while one that an administrator restored keeps it.
Revoking an earlier credential at any time also revokes every later one that still holds the key carried from it, so register the provider's new key on the current generation before revoking an old credential of a route in use.
A key that a person enters counts as a new key in every route, so the revocation does not find a key that was entered again by hand. To withdraw a key itself, revoke it at the provider as well.
A credential that never held a key, such as an unconfirmed one that was revoked, does not count as a revoked key.
A write or a lookup that the secret store refuses fails the Job, so the sync runs it again.
Only teams that the server created from `initial_teams` have the identifiers that the route binds; the Job names a listed team that existed under its name before in a warning, and such a team is not reached.
When the Job reports an unconfirmed credential, revoke it as a platform administrator and register one with the provider's key.

The server sends requests to the provider's endpoint and reaches the platform credentials through the Secrets Manager endpoint.
A NetworkPolicy selects addresses, not host names, so by default the server may connect to every public address on the port of `base_url`, 443 unless the URL names another.
When the provider's addresses are known, `egress_cidrs`, such as `["192.0.2.0/24"]`, admits only those ranges on that port, also private ones; the server connects only to the endpoint of a registered route either way.
The operator Job reaches the STS and Secrets Manager endpoints; its NetworkPolicy admits the addresses of the S3 and STS endpoints, which the site values list together, and those of the Secrets Manager endpoint.
Platform credentials are secrets that the server and the operator create outside the OpenTofu state, one per credential; the retirement procedure under [Deployment Removal](#deployment-removal) accounts for them separately.

## Directory Lookup

The variable `directory` connects the invitation form to the institution's LDAP directory, as the [server](../TroveServer/README.md#directory-lookup) describes:

```hcl
directory = {
  url           = "ldaps://directory.example.edu"
  bind_dn       = "cn=trove,ou=applications,dc=example,dc=edu"
  search_base   = "ou=people,dc=example,dc=edu"
  result_fields = ["name", "email"]
}
```

`identity_attribute` names the attribute whose value invitations name, by default `uid`. With `identity_provider` it holds the value of `identity_claim`, such as the institutional account name; without it, it holds the email address. `name_attribute`, `email_attribute` and `object_class` default to `displayName`, `mail` and `person`. `result_fields` lists the fields besides the identity that the form shows, and the server neither requests nor matches the others. The URL is `ldaps://`, or `ldap://` for StartTLS; the server never binds without TLS.

The directory module validates the variable. The site values add the [directory component](infrastructure/components/directory), write the `DIRECTORY_*` values into `trove-server-config`, set the port of the NetworkPolicy `allow-server-to-directory-egress` to the URL's port, and write the values' SHA-256 digest into the annotation `troveplatform.org/directory-digest` of the server's pod template, so a change replaces the server pods. The NetworkPolicy admits the server to public addresses on that port; the directory must be reachable at a public address from the NAT gateway. Removing the variable removes the component and the values.

### Directory Access

The deployment needs from its institution:

- A credential for this application only, with a password for a simple bind over LDAPS or StartTLS, and its distinguished name.
- Read and search access for this credential to the people below the search base: the identity attribute and the attributes of the allowed fields.
- The directory's address and port, reachable from the deployment's public address, and a certificate that the system roots verify.

The server shows what the directory releases to this credential and nothing else. Attributes that a person hides from applications stay hidden in the form. Searches and checks are audited and rate limited, and nothing the directory returns is stored.

### Directory Password

Configure the `directory` Keychain source in the [setup descriptor](#operator-environment-setup).
Review and apply `external-credentials` to initialize `directory-credentials` before
cluster synchronization. A missing value blocks `trove-directory-credentials` in wave -1.

The server reads the password from `/run/secrets/directory/password` at start, so a changed password applies after the server pods restart. It does not appear in the repository, the rendered manifests, the site values or the OpenTofu state.

## Revision and Image Digests

Normal candidate deployment requires an enabled, unfenced runtime. During fenced runtime recreation the normal root installation is blocked and the automated deployment function has no EKS access entry. Keep manual candidate deployment paused until the separate recovery bootstrap and qualification are approved.

The root's `spec.source.targetRevision` and six annotations in its `spec.source.kustomize.commonAnnotations` select what runs: `troveplatform.org/revision` with the commit, `troveplatform.org/server-digest`, `troveplatform.org/web-digest`, `troveplatform.org/fhir-validator-digest` and `troveplatform.org/document-extractor-digest` with the image digests, and `troveplatform.org/fhir-validator-identity` with the validator identity that the server expects.
Committed replacements in the [AWS Argo CD overlay](argocd-apps/aws/kustomization.yaml) copy them into every child that reads this repository, the Traefik values source, the server digest for the `infrastructure` publisher, and the image digests and validator identity annotation of the `apps` Application. Chart versions stay as committed.

A deployment writes only these fields and OpenTofu never writes them.
The cluster configuration sets the revision only when it creates the root and treats both fields as computed afterwards, so a plan reads them from the cluster and reports no change after a deployment.
An apply sends their current values back unchanged; if a deployment changes them between plan and apply, the apply fails with a field conflict and is planned again.

Setup uses `candidate-staging` for the first closed deployment. The final `deployment` stage records a plan only. For a separately approved operator promotion or return to a previous candidate, verify the exact artifact and use the provisioning role. Keep the current verified certificate and registration independent of application rollback.
In the [operator shell](#operator-shell), with the `candidate.json` from the `Trove-Published-Candidate` artifact of a published candidate:

```bash
./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/set_aws_revision.py --candidate candidate.json
```

Before the first deployment, confirm that the parent zone delegates the hosted zone: `dig +short NS ZONE` must print the name servers that `setup-account.sh` printed.
Without the delegation, Let's Encrypt cannot validate the DNS-01 challenge, so the certificate, the `infrastructure` and `apps` Applications and the root stay progressing, and the hostname does not resolve.

The command reads the commit, the four index digests and the validator identity from the publication evidence, checks the image repositories, patches only these fields of `root-aws` and prints the previous and new revision.
An automated sync keeps the source it started with, revision and annotations included, so the command then ends a running operation of the root whose source differs from the patched one, as `argocd app terminate-op` does, and waits until an operation with the patched source has started; it fails if none starts within `--wait-seconds`.
The Argo CD values end any sync after six hours, which leaves a first deployment time for the zone delegation and the certificate and keeps a child whose resources stay unhealthy from holding an old revision indefinitely.
Argo CD does not retry a failed sync of the same commit, digests and validator identity, for example one that ran out of time or retries: fix the cause and run the command again with the same candidate; it starts a new sync and succeeds once a sync of the patched source runs or has succeeded.
A child Application that reads this repository keeps an older commit while its own sync waits on a resource that stays unhealthy, for example a broken database that the new commit repairs.
After the root's sync has started, the command waits until the root has given each such child the new commit, ends a child's running sync of an older commit and prints what it did per child; Argo CD then syncs the child at the new commit.
The deployment function may only read and patch `root-aws`, so an automatic deployment relies on the six-hour limit for such a child, and this command repairs a stuck child sooner.
Start a new sync of a child whose sync of the current commit failed from the Argo CD interface or with `argocd app sync NAME`.
`--revision` with `--server-digest`, `--web-digest`, `--fhir-validator-digest`, `--document-extractor-digest` and `--fhir-validator-identity` replaces `--candidate`.
Argo CD then synchronizes the root and its children; follow it with `kubectl get applications -n argocd`.
Access Argo CD through a port forward to the `argocd-server` Service in the `argocd` namespace at `/argo`.

## Automatic Deployment

The [Deploy workflow](../.github/workflows/deploy.yml) deploys a published candidate to an environment.
[Build and Test](../.github/workflows/build-and-test.yml) runs it for `dev` after Publish Verified Images on every push to `main`, and on a manual run with `revision`, `publish` and `deploy` set, which deploys a feature-branch commit.
The workflow runs on a GitHub-hosted runner in the GitHub environment of the same name and never contacts the Kubernetes API.
The [Release workflow](../.github/workflows/release.yml) runs it for `staging` or `production` with the candidate of a release tag.
It runs only while the repository variable `TROVE_DEPLOYMENT_ENABLED` is `true`, so candidates can be published without being deployed.
The variable applies to every environment. During a [Runtime Rebuild](#runtime-rebuild) a repository administrator sets it to `false` when a push or a release can deploy to the environment.

`staging` and `production` require reviewers and admit only release tags, which have no prefix:

| Environment | Releases | Tag policies |
| --- | --- | --- |
| `staging` | Prereleases and versions below 1.0.0 | `0.*.*`, `1.*.*-*` |
| `production` | Stable versions from 1.0.0 | `1.*.*` |

The pattern `1.*.*` also admits prerelease tags such as `1.2.0-beta.1`; the Release workflow deploys them only to `staging`.
A later major version needs its own policies.

Protect release tags with two tag rulesets for `*.*.*`:

- One restricts creation. Its bypass actors are the people who may create a release.
- One prohibits update and deletion and has no bypass actors, so a release tag never changes.

### Deployment Function

The [infrastructure configuration](terraform/aws/deploy-function.tf) creates the function `trove-ENVIRONMENT-deploy` from [`deploy_function.py`](tools/deploy_function.py) and [`set_aws_revision.py`](tools/set_aws_revision.py), with the Python standard library and the runtime's AWS SDK.
Its request carries exactly the commit, the four images and the validator identity of a candidate's `candidate.json`.
[`deploy_candidate.py`](tools/deploy_candidate.py) builds it from that file: `revision` is the file's `sourceRevision`, and its other fields, such as `schemaVersion`, `run`, `attempt` and `tag`, are not part of the request:

```json
{"revision": "COMMIT",
 "images": {"server": {"repository": "ghcr.io/schmiedmayerlab/trove-server", "digest": "sha256:..."},
            "web": {"repository": "ghcr.io/schmiedmayerlab/trove-web", "digest": "sha256:..."},
            "validator": {"repository": "ghcr.io/schmiedmayerlab/trove-fhir-validator", "digest": "sha256:..."},
            "authoring": {"repository": "ghcr.io/schmiedmayerlab/trove-authoring-worker", "digest": "sha256:..."}},
 "validatorIdentity": "sha256:..."}
```

With the further field `"confirmOnly": true` it writes nothing. It refuses unless the root has exactly this commit, these digests and this validator identity, its last sync succeeded at this commit, and it and its children are synced and healthy.
The Argo CD values report a child as healthy only when its status describes its current source, so an earlier healthy status does not count.
It refuses other fields, other repositories, malformed values and the all-zero placeholder digest and identity.
The validator identity is not part of the image, so it is checked only for its format; the publication approval covers it.
For each digest it reads the image index from GitHub Container Registry anonymously, checks the digest of every document it reads, requires a `linux/amd64` image, and requires the `org.opencontainers.image.revision` label of every platform image to name the commit.
It then performs the calls of the operator command under [Revision and Image Digests](#revision-and-image-digests), ending a running operation of another source, starting a new sync after a failed sync of the same source, and waiting up to 150 seconds for a sync of the new source to run, and returns the previous and the new revision.
It does not check that a commit is on `main`.
It neither lists nor patches child Applications, so a child whose running sync still uses an older commit ends at the six-hour sync limit; the operator command under [Revision and Image Digests](#revision-and-image-digests) ends it sooner.

The function runs in the private subnets with a security group that allows outbound HTTPS only.
It reaches the Kubernetes API through the private endpoint, which admits the security group, and the registry through the NAT gateway.
Its Kubernetes token is a presigned STS `GetCallerIdentity` request, made like `aws eks get-token` without a network call.

| Identity | Access |
| --- | --- |
| `trove-ENVIRONMENT-deploy` role | Carries the boundary. Writes the function's log group and manages its network interfaces; nothing else. |
| EKS access entry of that role | No access policy; the Kubernetes group `trove-deployment`. |
| `trove-deployment` Role in `argocd` | `get` and `patch` on the Application `root-aws`, created by the [cluster configuration](terraform/aws-cluster/deployment.tf). |

Kubernetes RBAC cannot limit which fields a patch writes.
The function's client sends only three bodies: the patch of the revision and the six annotations of the request, the patch that ends a running operation, and the `.operation` patch that starts a new sync of the root's source after a failed one, whose source must carry the request's revision and annotations. It refuses every other body; the [function tests](tools/tests/test_deploy_function.py) confirm it.
The first stage of the [budget controls](#budget-controls) sets the function's reserved concurrency to zero, so invocations are refused until an administrator runs the recovery step.

### Deploy Workflow

A deployment runs these steps:

1. Read `candidate.json` from the evidence that the run uploaded, by its artifact ID, and require its commit to be the run's commit. A release run uploads the unchanged evidence of the candidate that it promotes.
2. Request the revision endpoint `https://HOSTNAME/api/v0/revision`, which answers without authentication with `{"revision": "COMMIT"}`. If it does not answer within about a minute, stop and investigate the runtime before any separately approved [operator deployment](#revision-and-image-digests).
3. If the instance serves the commit, skip to the smoke check. If the commit is an ancestor of the deployed commit, a push run ends without deploying, because a later push deployed first, and a manual run or a release stops; returning to an earlier commit is the operator command. Stop if `TroveServer/Sources/TroveServer/Migrations` or `TroveInfrastructure/database-operator` differ between the deployed commit and the commit, as described under [Development Database Reset](#development-database-reset). Stop also if a file differs that only an apply of the cluster configuration delivers, as described under [Changed Cluster Configuration](#changed-cluster-configuration).
4. Check that the deployment environment supplies a valid role ARN, assume the GitHub deployment role through OpenID Connect and invoke the function once. A release first checks that its tag still names the verified object.
5. Poll the revision endpoint for up to 30 minutes until the instance serves the commit. The Argo CD values end a sync after six hours.
6. Smoke check: the revision endpoint, the dashboard at `https://HOSTNAME/` and the OpenID configuration of the realms `trove` and `trove-researchers` at `https://HOSTNAME/auth/realms/REALM/.well-known/openid-configuration` each answer 200 over TLS with a certificate valid for the hostname.
7. A release then asks the function to confirm the images, because the instance reports only its commit and another candidate of that commit can have other digests. The step asks again for up to 15 minutes while the sync of these digests has not completed or a child is not synced and healthy. If it still fails then, run the failed deployment job again once `root-aws` is synced and healthy. A failed sync starts again with the [operator command](#revision-and-image-digests). The step stops at once when the environment has other digests: replace them with the [operator command](#revision-and-image-digests), verify the environment and run the failed deployment job again.

One deployment runs at a time per environment, and a running deployment is never cancelled: Build and Test runs each push in its own concurrency group without cancellation, and scheduled and manual runs in groups of their own, so a later push to `main` does not cancel the earlier commit's deployment; its own deployment waits for the running one.
GitHub keeps one pending deployment per environment, so a newer run replaces a pending one.
GitHub's deployment history of the environment lists each deployment.

Use the [reviewed GitHub stage](#planning-and-applying) for the `dev` environment. Require reviewers and restrict deployment refs. After approval, the stage reconciles the following settings.

| Setting | Value |
| --- | --- |
| Secret `AWS_DEPLOY_ROLE_ARN` | ARN of the role `trove-dev-github-deploy` |
| Variable `AWS_REGION` | Region of the account setup |
| Variable `TROVE_HOSTNAME` | The `hostname` output of the infrastructure configuration |

The administrator then sets the repository variable `TROVE_DEPLOYMENT_ENABLED` to `true`, after the operator has deployed the first commit.

Only jobs that satisfy the environment’s deployment ref policy and reviewer requirements receive access to the role.
A manual candidate run on `main` with `revision` set to a feature-branch commit deploys that commit.
A deployment applies the commit's manifests, including Applications, RBAC and NetworkPolicies, with Argo CD's cluster permissions.
Verify the exact published candidate and its manifests before granting the separate deployment approval.
The next deployment from `main` replaces a feature-branch commit.

### Changed Cluster Configuration

A deployment changes only the revision and the six annotations of `root-aws`. The Argo CD release with its values, the `trove` project and the site patches of the root come from [`terraform/aws-cluster`](terraform/aws-cluster) and change only when that configuration is applied. The Deploy workflow therefore stops when [`site-patches.yaml.tftpl`](terraform/aws-cluster/site-patches.yaml.tftpl), another source of the root or the Argo CD chart version differs between the deployed commit and the requested one, and names the changed files. The operator then deploys that commit:

1. Read the release notes of the new commit and review its infrastructure plan. Follow [Runtime Rebuild](#runtime-rebuild) instead when the notes require it or when the plan replaces or removes a runtime resource.
2. Check out the new commit in the dedicated checkout and set `configuration_revision` in the descriptor to it. If a deployment ran since the descriptor's `candidate` was recorded, [record it](#recording-a-deployment). If the certificate was renewed, [record the renewal](#recording-a-renewal). The descriptor names the running candidate until step 5, because the `cluster` stage compares it with the live root.
3. If `terraform/aws` has changes, plan and apply them with `infra` in the [operator shell](#operator-shell), with the variable file `AWS_VARS` from [Rebuild Preparation](#rebuild-preparation).
4. From `TroveInfrastructure`, run `python3 tools/setup_aws_environment.py "$SITE" plan cluster`, review the changed patches and apply the record. The plan verifier renders the present root from the template of the commit that it runs, and the new one from the checkout. It refuses a root with any other patches.
5. Deploy the new candidate with the operator command under [Revision and Image Digests](#revision-and-image-digests) and [record it](#recording-a-deployment). When the database schema changed as well, use the [reset](#development-database-reset) instead.

Between steps 4 and 5 the new patches apply to the manifests of the running commit, so run step 5 directly afterwards. When Argo CD cannot render this combination, the running resources stay as they are and the stage reports the error. Step 5 ends this state.

## Development Database Reset

Development schemas target fresh databases, so a commit whose schema sources differ from the deployed commit stops the Deploy workflow.
[`reset_aws_database.py`](tools/reset_aws_database.py) deletes the Trove database with its volumes, all live artifacts and the platform inference credentials, and deploys the new commit on an empty database. The Keycloak database, the archives, the backup bucket and every other secret remain.

The [platform inference credentials](#inference-provider) are the secrets `trove-dev-inference-platform-UUID`. Their names derive from the route, so the new database creates secrets with the same names, and Secrets Manager refuses a name that exists or is scheduled for deletion. The reset therefore deletes them without a recovery window. Keys that an administrator registered or rotated are lost; the operator Job imports the key from `inference-provider-key` again. A database that is later restored from an archive of an earlier generation refers to deleted secrets; an administrator then revokes its platform credential and registers another.

Complete a restore up to `recover open` before a reset. [Repeat a refused recovery](#repeating-a-refused-recovery) of `keycloak-db` first, because the reset keeps that database.

With bounded recovery, [`run_aws_procedure.py`](tools/run_aws_procedure.py) runs the whole reset under a new [archive generation](#archive-generations), from the preflight to the open site. Put the published `candidate.json` at the descriptor's `candidate` path, check out the candidate's commit in the dedicated checkout, and run from `TroveInfrastructure`:

```sh
python3 tools/run_aws_procedure.py "$SITE" reset
```

The command derives the generation, the digests, the certificate values and the activation record, and writes the [descriptor](#operator-environment-setup) and the variable files. With the private API setting, open a [`connect` session](#planning-and-applying) with the present descriptor before you replace the candidate, and keep it open until the command has finished. It asks for three approvals. At a terminal it waits for the hash of each. Without one it prints the review, the hash and the next command, and ends with status 3; continue with `--approve SHA256`.

1. **Start**, after a preflight that changes nothing. The preflight checks the candidate, the sources, the credentials, the registered certificate, the Applications, the runs of the certificate publisher and the backup schedules, and plans the closed site. It refuses a site that a daily backup, a renewal of the certificate or another configuration change would disturb, and it names every other database cluster, workload or Service in the namespace that would not end with the site. The finished first publication Job of a newly provisioned site is among them and may be removed. The command then records the new generation in the infrastructure outputs and takes the inventory. The site stays online.
2. **Deletion** of what the inventory lists: the Trove database, its claims and volumes, the live artifacts and the platform credentials with their ARNs and version identifiers. The command repeats the checks of the preflight directly before it deletes anything. An inventory that has changed since its approval needs another one. The approval covers the exact candidate file, and of the storage only the listed objects, by their identifiers. Storage that appears later is kept, and the command stops and names it. Every listed EBS volume is deleted by its own identifier, also when its PersistentVolume is gone. One that stays attached is kept and named. Each credential is compared again directly before its own deletion. The site goes offline with the deletion. The command then closes the site for the new candidate, issues from the registered certificate, opens the site internally, starts the base backups, runs `reconcile` and `verify`, and confirms a run of the certificate publisher.
3. **Public access**, the approval of the last `cluster` stage. The site stays offline until this approval, so a late one prolongs the outage. The command then checks that the site serves the candidate.

Between the approvals a stage continues only when its plan holds exactly the changes of that stage. Except for the candidate and the paused sync, a change of the live root Application stops the command. Correct the root first. The site keeps its registered certificate. When cert-manager requests a certificate for it, the command stops.

After a failure or an interruption, correct the reported cause and run the same command again. It continues where it stopped. Six causes need more than that:

- A failed run of the certificate publisher stops the preflight, the deletion, the internal stage and the public stage. Read its log, then delete that Job. After `unsettledHistory`, wait for a completed run first.
- A changed tool needs its new commit as `configuration_revision` in the descriptor. An OpenTofu apply that ended early is finished with the unchanged tool first.
- A state lock that an interrupted OpenTofu run left is removed by hand, as [Planning and Applying](#planning-and-applying) describes.
- A request for the site's certificate stops every run until the request no longer exists.
- A renewal that became due stops every stage that can create the Certificate, as [Renewal During a Reset](#renewal-during-a-reset) describes.
- A `trove-db` that replaced the new database after its base backup started stops the reset, which then cannot finish and deletes nothing further. Stop and report it.

When the inventory or the plan of the public stage changed, the command asks for that approval again.
The daily backups run between 02:45 and 04:30 UTC. The command refuses the start and the deletion when this window or another scheduled backup falls into the next 90 minutes, the expected outage, and while a backup runs. The clock is checked again before the server stops and before the first deletion. After such a refusal, the database is intact, and a site that is already stopped can be brought back as under [Abandoning a Reset](#abandoning-a-reset). As long as the reviewed database is intact, a repeated command makes every check of the first one. Once the database is being deleted, the command continues inside the window with a warning, because the data is already incomplete and waiting only prolongs the outage. It still stops while a backup of `keycloak-db` or of the artifacts runs, and continues when it is repeated afterwards.

Its records are in `trove-dev-operator/reset-GENERATION` next to the descriptor. The command runs only in `dev`. Every other environment keeps one approval per setup stage, and there the approval of public access and the confirmations of the [restore tool](#replacing-a-cluster) are entered at a terminal.

For a diagnosis, `reset_aws_database.py` without `--yes` prints the inventory and changes nothing. Run it in the [operator shell](#operator-shell):

```bash
./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/reset_aws_database.py \
  --environment dev --candidate candidate.json --new-generation "$ARCHIVE_GENERATION" \
  --artifact-bucket "$(output -raw artifact_bucket)" \
  --backup-bucket "$(output -raw backup_bucket)"
```

An isolated dev environment with disposable recovery has no generation. The command then takes `--no-backups` in place of `--new-generation` and `--backup-bucket`, and requires the applied disposable policy and the absence of every backup resource:

```bash
./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/reset_aws_database.py \
  --environment dev --candidate candidate.json --no-backups \
  --artifact-bucket "$(output -raw artifact_bucket)"
```

Review the inventory and repeat the command with `--yes` after approval.

### Renewal During a Reset

The reset removes the Certificate `trove-main-tls-cert` and creates it again from the stored pair. Cert-manager requests a new certificate at once when the renewal time of that pair has passed, normally 30 days before it expires. The command records the renewal time before the deletion and checks it before each plan, apply and sync that can create the Certificate. Eight hours before that time it stops, and nothing of the stage is applied. A sync that a stage started can run for six hours after the command has ended.

With an earlier deadline than the end of the reset, one renewal is the way to continue. It counts toward the [issuer's rate limit](#production-issuer-renewal) and needs its own approval. The Trove database is not involved, and the stored certificate stays valid meanwhile.

1. If the command stopped before `certificate-issuance` completed, plan and apply that stage by itself:

   ```sh
   python3 tools/setup_aws_environment.py "$SITE" plan certificate-issuance --record "$RECORD"
   python3 tools/setup_aws_environment.py "$SITE" apply certificate-issuance --record "$RECORD" --approve "$APPROVAL"
   ```

2. Wait until the Certificate is ready with a later `status.renewalTime`. Then delete the finished CertificateRequest, because the reset stops while an unknown one exists.
3. Run the reset again. The internal stage starts the certificate publisher, which stores the new pair. The stage or the later check of the publisher then stops, because the descriptor names the earlier version.
4. Read the new version from the publisher's log line `Confirmed TLS version`, and its fingerprint from [`verify_aws_certificate.py`](tools/verify_aws_certificate.py) with `--stored-only`. Write both into the descriptor as `current_version` and `leaf_sha256`, and run the reset again. It plans the stage with the new version.

When the command had already asked for public access, only the steps 2 and 4 apply. The command then discards the activation record and the plan of the public stage, which name the earlier version, writes the record again and asks for another approval.

Finish an interrupted opening of public access before the certificate is renewed, by repeating the command until eight hours before the renewal time. If the renewal came between, the command can neither complete nor plan the public stage, and the way out is to remove the runtime and build it again as under [Runtime Rebuild](#runtime-rebuild).

### Abandoning a Reset

A stopped reset can be given up only while the `trove-db` Cluster of the inventory exists and is not being deleted, which means that it has no `metadata.deletionTimestamp`. Otherwise complete the reset. To give it up, plan and apply `terraform/aws` with the earlier archive generation again in the [operator shell](#operator-shell), because the setup command refuses the infrastructure stage of a public site. The reset keeps the variables of the applied state:

```bash
PLAN="$OPERATOR_DIR/abandon.tfplan"
infra --setup plan \
  -var-file="$OPERATOR_DIR/reset-GENERATION/preflight-aws/site.tfvars.json" -out="$PLAN"
infra --setup apply "$PLAN"
```

Then move the directory `reset-GENERATION` out of the operator directory, restore the earlier candidate and, from `previous-site.json` in that directory, the descriptor, and turn automated sync on:

```bash
kubectl patch application root-aws --namespace argocd --type merge \
  --field-manager trove-deployment --patch '{"spec": {"syncPolicy": {"automated": {"prune": true, "selfHeal": true, "enabled": true}}}}'
```

The sync of the root turns the sync of `infrastructure` and `apps` on again, and the sync of `apps` starts the server. Argo CD does not repeat a sync that the reset ended. If one of the three shows a failed sync, start a new one, the root first, for example with `argocd app sync root-aws`.

## Development Sizing

The `aws-dev` overlays, [`apps/aws-dev`](apps/aws-dev/kustomization.yaml) and [`infrastructure/aws-dev`](infrastructure/aws-dev/kustomization.yaml), change sizing: one server and one web replica without disruption budgets, database volumes of 10 GiB for `trove-db` and 20 GiB for `keycloak-db`, and requests of 100m CPU and 256 MiB for the server and each database, 250m CPU and 768 MiB for Keycloak and 100m CPU and 2 GiB for the FHIR validator.
`apps/aws-dev` also sets `VITE_DEVELOPMENT_PREVIEW` to `true`, so the dashboard marks every page as a development preview whose data may be reset; the `aws` overlay leaves it off.
`apps/dev` and `infrastructure/dev` are the local kind overlays.

The two `t3.large` nodes provide about 3.8 CPUs and 14 GiB of allocatable memory.
The declared requests add up to about 1.6 CPUs and 5.3 GiB:

| Pods | CPU | Memory |
| --- | ---: | ---: |
| Server, web and Keycloak in the `aws-dev` overlays | 400m | 1,152 MiB |
| FHIR validator with its TLS proxy, and the document extractor | 120m | 2,144 MiB |
| The two database instances with their Barman Cloud sidecars | 220m | 640 MiB |
| Schema Job while it runs | 100m | 256 MiB |
| Artifact copy while it runs | 50m | 128 MiB |
| AWS Load Balancer Controller, two replicas | 100m | 256 MiB |
| EKS add-ons: VPC CNI, kube-proxy, CoreDNS and EBS CSI driver | about 630m | about 860 MiB |

Argo CD, Calico, cert-manager, External Secrets, the CloudNativePG operator, the Barman Cloud plugin and Traefik declare no requests.
A drain does not fit on one node: a `t3.large` node holds at most 35 pods with the VPC CNI, fewer than the platform runs, and the database volumes are bound to the availability zone of their node.
With one node in each of the two zones, a node drain or replacement stops the pods that do not fit and the databases on that node until it returns.

## Deployment Verification

`GET https://HOSTNAME/api/v0/revision` answers without authentication with the commit the running server image was built from, as `{"revision": "<commit>"}`, or with `503` when the image was built without one.

The checks below run against the target cluster, which local renders do not replace.
Run them in the [operator shell](#operator-shell), which uses the isolated configuration and backend of the environment.

For private access, keep the [setup connection](#kubernetes-api-access) open during verification.
The scoped kubeconfig already specifies the loopback address and the original TLS server name.

Record the results as described under [Evidence Record](#evidence-record).
Before study data is used, data checks complete the verification: a synthetic artifact uploaded, downloaded and deleted across a refresh of the server's web identity credentials, a synthetic event validated, and a restore of the databases, the artifacts and the matching keyring as under [Restore Check](#restore-check).
Use an AWS account that is approved for the data it will hold.
High availability and egress for additional integrations require site configuration.

If an Application's health looks stale, for example Progressing while every resource it names is ready, refresh it with `kubectl annotate application -n argocd NAME argocd.argoproj.io/refresh=normal`.

### Argo CD

Every Application is `Synced` and `Healthy`.
Compare `/api/v0/revision` with the candidate’s `sourceRevision`. Check the running
images against the published index and platform digests, including the server
image used by the certificate publisher. A matching revision alone does not
establish image identity.

The children that read this repository, and the values source of `traefik`, are at the deployed commit; the chart-only children are at their pinned chart versions.
The root's revision and annotations equal `sourceRevision`, the four `images.*.digest` values and `validatorIdentity` of the deployed `candidate.json`:

```bash
kubectl get applications -n argocd
kubectl get application -n argocd root-aws \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}{.spec.source.kustomize.commonAnnotations}{"\n"}'
jq '{sourceRevision, digests: (.images | map_values(.digest)), validatorIdentity}' candidate.json
```

### Workload Identity and Secrets

With access to impersonate service accounts on the intended EKS context, check the controller's effective TokenRequest permission.
`EKS_CONTEXT` is the scoped kubeconfig context `trove-ENVIRONMENT`.
Expect `yes` for the first check and `no` for the other two.

```bash
controller=(
  kubectl --context "${EKS_CONTEXT:?Set EKS_CONTEXT to the intended EKS context}"
  --as=system:serviceaccount:external-secrets:external-secrets-sa
  --as-group=system:serviceaccounts
  --as-group=system:serviceaccounts:external-secrets
  --as-group=system:authenticated
)
"${controller[@]}" auth can-i create serviceaccounts/external-secrets-sa --subresource=token -n external-secrets
"${controller[@]}" auth can-i create serviceaccounts/default --subresource=token -n external-secrets
"${controller[@]}" auth can-i create serviceaccounts/external-secrets-sa --subresource=token -n trove
```

The server logs at `warning` and does not report its storage credentials, and the provisioning role cannot read CloudTrail events.
Its use of web identity shows in four places:

```bash
kubectl get pod -n trove -l app=trove-server,pod-template-hash -o json | jq '.items[] | {
  ready: (.status.conditions[] | select(.type == "Ready") | .status), started: .status.startTime,
  containers: [.spec.containers[] | {name, env: [.env[]?.name | select(test("^(AWS|S3)_"))]}]}'
kubectl get configmap -n trove trove-server-config -o json | jq '.data | with_entries(select(.key | test("^(AWS|S3)_")))'
aws iam get-role --role-name trove-ENVIRONMENT-server \
  --query 'Role.{trust: AssumeRolePolicyDocument.Statement, lastUsed: RoleLastUsed}'
```

- `trove-server-container` has `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE` from the IRSA webhook, and `document-extractor` has neither.
- The ConfigMap sets `S3_AUTH_MODE=aws-web-identity`, `S3_BUCKET` and `S3_REGION`, and no pod or ConfigMap sets the variables listed under [Identity and Storage](#identity-and-storage) as unset.
- The role trusts only `system:serviceaccount:trove:trove-server` with audience `sts.amazonaws.com`, and `RoleLastUsed` follows the server pod's start.
- The server pod is ready. In web identity mode the server checks the bucket and its versioning before it serves, so readiness shows that these requests succeeded with the role.

OpenTofu manages eleven Secrets Manager containers for eight generated values and three external credentials. Each platform inference credential has a separate secret outside the state.
In development, staging and production, the operator provisions `tls-certificate` for the [stored certificate](#stored-certificate) outside the state before applying infrastructure.
Eight ExternalSecrets map seven of the generated secrets, because `keycloak-db-credentials` feeds both `keycloak-db-secret` and `keycloak-postgres-credentials`.
With an identity provider, `keycloak-identity-provider-secret` maps `identity-provider-credentials`, with an inference provider, `trove-inference-keyring` maps `inference-keyring`, and with a directory, `trove-directory-credentials` maps `directory-credentials`.
The store is valid and ready, and every ExternalSecret reports `SecretSynced`:

```bash
kubectl get clustersecretstore secret-store
kubectl get externalsecrets -A
kubectl get cronjob -n trove trove-certificate-publisher  # registered trusted environment only
```

For the production issuer, run [Certificate Verification](#certificate-verification). A restore outside the renewal window should have no new CertificateRequest. `kubectl get certificaterequests -n trove` lists none named `trove-main-tls-cert-*`.

### Databases and Realm Import

Both claims are `Bound` on `trove-ebs`, both clusters are healthy with `ContinuousArchiving` true (see [Backups](#backups)), and the Trove database has the `timescaledb` extension:

```bash
kubectl get pvc -n trove
kubectl get cluster -n trove trove-db keycloak-db \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}{end}'
kubectl exec -n trove "$(kubectl get pod -n trove -l cnpg.io/cluster=trove-db,cnpg.io/instanceRole=primary -o name)" \
  -c postgres -- psql -U postgres -d trove -At -c "select extversion from pg_extension where extname = 'timescaledb';"
```

The realm import is the Job `keycloak-config-cli`, an Argo CD `PostSync` hook of the `infrastructure` Application that runs after each of its syncs and replaces the previous Job.
Its log ends with `keycloak-config-cli ran in` and contains no `ERROR`:

```bash
kubectl get job -n trove keycloak-config-cli
kubectl logs -n trove job/keycloak-config-cli | grep -E 'ran in|ERROR'
```

To run the import again, sync `infrastructure` at its current revision, with `argocd app sync infrastructure` or without the Argo CD CLI:

```bash
revision=$(kubectl get application -n argocd infrastructure -o jsonpath='{.status.sync.revision}')
kubectl patch application -n argocd infrastructure --type merge -p "{\"operation\": {
  \"initiatedBy\": {\"username\": \"operator\"}, \"sync\": {\"revision\": \"$revision\",
  \"syncOptions\": [\"CreateNamespace=true\", \"ServerSideApply=true\"]}}}"
```

### NetworkPolicies

[`probe-pods.yaml`](tools/platform-check/probe-pods.yaml) starts three pods without credentials for 30 minutes: `trove-network-check-outside` in `default` with the server's label, which counts only in `trove`; `trove-network-check-unlisted` in `trove` with a label that no rule admits; and `trove-network-check-server-label` in `trove` with the server's label, a positive control that never becomes ready, so the server Service never routes to it.
[`probe.sh`](tools/platform-check/probe.sh) runs in a probe pod and reports for each `HOST:PORT` whether a TCP connection was established:

```bash
kubectl apply -f ../../tools/platform-check/probe-pods.yaml
kubectl wait --for=jsonpath='{.status.phase}'=Running pod -A -l troveplatform.org/check=network --timeout=5m
validator=$(kubectl get pod -n trove -l app=trove-fhir-validator -o jsonpath='{.items[0].status.podIP}')
balancers=($(output -json load_balancer_addresses | jq -r '.[] + ":443"'))
endpoints=($(output -json storage_endpoint_ips | jq -r '.[] + ":443"'))
targets=("$validator:8443" trove-fhir-validator.trove.svc:8443 trove-db-rw.trove.svc:5432 keycloak-db-rw.trove.svc:5432
  keycloak.trove.svc:8443 trove-server-service.trove.svc:8080 kubernetes.default.svc:443 "${balancers[@]}" "${endpoints[@]}" example.com:443)
for pod in default/trove-network-check-outside trove/trove-network-check-unlisted trove/trove-network-check-server-label; do
  echo "$pod"
  kubectl exec -i -n "${pod%/*}" "${pod#*/}" -- sh -s -- "${targets[@]}" < ../../tools/platform-check/probe.sh
done
kubectl exec -n trove trove-network-check-unlisted -- nslookup trove-db-rw.trove.svc.cluster.local
```

| Target | `outside` | `unlisted` | `server-label` |
| --- | --- | --- | --- |
| Validator pod and Service, port 8443 | blocked | blocked | connected |
| `trove-db-rw`, port 5432 | blocked | blocked | connected |
| `keycloak-db-rw`, port 5432 | blocked | blocked | blocked |
| `keycloak`, port 8443 | blocked | blocked | blocked |
| `trove-server-service`, port 8080 | blocked | blocked | blocked |
| `kubernetes` in `default`, port 443 | not restricted | blocked | blocked |
| Load balancer addresses, port 443 | not restricted | blocked | connected |
| Storage endpoint addresses, port 443 | not restricted | blocked | connected |
| `example.com`, port 443 | not restricted | blocked | connected with an [inference provider](#inference-provider) on port 443 without `egress_cidrs`, otherwise blocked |

`default` has no NetworkPolicies, so they do not restrict the egress of the `outside` pod.
With an inference provider the server may connect to every public address on the port of `base_url`, 443 unless the URL names another. With `egress_cidrs` it reaches only those ranges; add an address of the provider and its port to `targets`, which `server-label` reaches and `unlisted` does not.
The name lookup from `unlisted` succeeds: every pod in `trove` except the validator may query DNS.

The database pods may connect to the Kubernetes API. Expect `connected`:

```bash
kubectl exec -n trove "$(kubectl get pod -n trove -l cnpg.io/cluster=trove-db,cnpg.io/instanceRole=primary -o name)" \
  -c postgres -- timeout 5 bash -c 'exec 3<>/dev/tcp/kubernetes.default.svc/443 && echo connected'
```

The validator has no egress and resolves names only through the loopback address.
[`socket_probe.py`](tools/platform-check/socket_probe.py) checks this inside the validator container, which has Python and no curl.
Expect `name not resolved` for the name and `blocked` for every address:

```bash
database=$(kubectl get service -n trove trove-db-rw -o jsonpath='{.spec.clusterIP}')
kubectl exec -i -n trove deploy/trove-fhir-validator -c fhir-validator -- python3 - \
  trove-db-rw.trove.svc.cluster.local:5432 "$database:5432" "${balancers[@]}" "${endpoints[@]}" 1.1.1.1:443 \
  < ../../tools/platform-check/socket_probe.py
```

Keep the probe pods for the route checks below.

### Certificates and TLS Routes

[`tls-check.sh`](tools/platform-check/tls-check.sh) prints the Certificate's revision and dates, the certificate that Traefik serves, and the answers of the routes `/`, `/api/v0/revision` and the OpenID configuration of the realms `trove` and `trove-researchers`.
It checks them from outside and from the probe pods `outside` and `server-label` of [NetworkPolicies](#networkpolicies) while they run, and it reads the certificate that the server, web and Keycloak pods serve through port forwards:

```bash
./kubectl-operator.sh "$KUBECONFIG" bash ../../tools/platform-check/tls-check.sh "$(output -raw hostname)"
```

Each route answers `200` with `verify=0`, from outside and from inside.
Inside the cluster, the answers come from the addresses in the `load_balancer_addresses` output, which shows the return path from the private subnets through the NAT gateway to the load balancer.
The probe pod with the server's label shows the return path under the server's NetworkPolicies.

For a trusted renewal, compare the checks before and after publication. [Rehearsal](#forced-renewal) uses an untrusted issuer and cannot establish the trusted route or sign-in results below.
Traefik serves the new serial at once, the server and web pods within about two minutes, and Keycloak within an hour of the Secret update.
No pod restarts: the start times and restart counts in `kubectl get pods -n trove` stay the same.
The realm import and the server reach Keycloak through the load balancer and verify its certificate.
Run the realm import again as under [Databases and Realm Import](#databases-and-realm-import); it completes only over a verified connection.
The server fetches a realm's signing keys over a new connection when its cached key set expires or a token names an unknown key.
A request with an unsigned token that names the researcher realm as issuer and an unknown key makes it fetch them.
The answer is `401` after a successful fetch; a failed fetch answers `503` and logs `Signing-key verification temporarily unavailable`:

```bash
part() { printf '%s' "$1" | base64 | tr '+/' '-_' | tr -d '=\n'; }
hostname=$(output -raw hostname)
now=$(date +%s)
header=$(part "{\"alg\": \"RS256\", \"typ\": \"JWT\", \"kid\": \"renewal-check-$now\"}")
claims=$(part "{\"iss\": \"https://$hostname/auth/realms/trove-researchers\", \"aud\": \"renewal-check\",
  \"sub\": \"renewal-check\", \"exp\": $((now + 300)), \"email\": \"renewal-check@example.org\", \"roles\": []}")
curl -sS -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $header.$claims.c2lnbmF0dXJl" \
  "https://$hostname/api/v0/groups"
kubectl logs -n trove deploy/trove-server -c trove-server-container | grep 'Signing-key'
```

Delete the probe pods afterwards:

```bash
kubectl delete pod -A -l troveplatform.org/check=network
```

### Evidence Record

Each verification of an environment is recorded in `TroveInfrastructure/evidence/aws-ENVIRONMENT.json`, which a later verification updates; Git keeps the earlier versions.
The [schema](evidence/record.schema.json) defines the entries: the release and configuration digests, region, storage, runtime roles, provider routes, backup and audit retention, restore test, limits, objectives, data policy and approvals, operator, decision, pilot report and review date.
Each entry is marked as one of the following:

| Status | Meaning |
| --- | --- |
| `verified` | Shown by the named checks. Each names the SHA-256 of its retained output. |
| `attested` | Stated by the named role or service. |
| `planned` | Intended and not in effect. |
| `unknown` | Not determined. |

The record names roles and resources by purpose, such as the server role or the backup bucket, and contains no account numbers, ARNs, IP addresses or resource IDs.
Command logs, plans and outputs contain them, so they stay outside the repository.

[`record_deployment_evidence.py`](tools/record_deployment_evidence.py) writes the record from the published candidate, the results of the checks, GitHub's approvals of the publication and deployment runs and the digests of the reviewed configuration files.
The remaining entries come from a file that names the checks or the role behind each value.
The command refuses a value whose check did not pass and any record with an identifier listed above.
From `TroveInfrastructure`:

```bash
gh api repos/SchmiedmayerLab/Trove/actions/runs/RUN/approvals > approvals.json
python3 tools/record_deployment_evidence.py --environment "$TROVE_ENVIRONMENT" --candidate candidate.json \
  --release-check CHECK --approvals approvals.json --checks index.tsv \
  --configuration "site configuration=SITE_FILE" --entries entries.json \
  --output "evidence/aws-$TROVE_ENVIRONMENT.json"
```

`python3 tools/record_deployment_evidence.py --help` describes the format of each input.

## Cost Estimate

Estimated cost of the development sizing in `us-west-2`, from the on-demand list prices on the AWS pricing pages for [EKS](https://aws.amazon.com/eks/pricing/), [EC2](https://aws.amazon.com/ec2/pricing/on-demand/), [EBS](https://aws.amazon.com/ebs/pricing/), [VPC, NAT gateway and public IPv4 addresses](https://aws.amazon.com/vpc/pricing/), [PrivateLink](https://aws.amazon.com/privatelink/pricing/), [Elastic Load Balancing](https://aws.amazon.com/elasticloadbalancing/pricing/), [Secrets Manager](https://aws.amazon.com/secrets-manager/pricing/), [CloudWatch](https://aws.amazon.com/cloudwatch/pricing/) and [Route 53](https://aws.amazon.com/route53/pricing/).
Usage charges, such as data processed by the NAT gateway and endpoints, data transfer, artifact storage and requests, and Route 53 queries, are small for a development deployment and not included.
Confirm the prices on those pages before relying on the figures.

| Service | Resources | Assumed price | Per day (USD) | Per month (USD) |
| --- | --- | --- | ---: | ---: |
| EKS | One cluster, standard support | 0.10 per hour | 2.40 | 73.00 |
| EC2 | Two `t3.large` on-demand nodes | 0.0832 per hour each | 3.99 | 121.47 |
| EBS | Two 20 GiB node volumes and database volumes of 10 and 20 GiB, gp3 | 0.08 per GiB-month | 0.18 | 5.60 |
| NAT gateway | One gateway | 0.045 per hour | 1.08 | 32.85 |
| Interface endpoints | S3, STS and Secrets Manager in two zones | 0.01 per hour per zone | 1.44 | 43.80 |
| Network Load Balancer | One load balancer, at most one capacity unit | 0.0225 per hour and 0.006 per capacity unit hour | 0.68 | 20.81 |
| Public IPv4 addresses | NAT gateway and two load balancer addresses | 0.005 per hour each | 0.36 | 10.95 |
| Secrets Manager | Twelve secrets and one per platform inference credential, assuming thirteen | 0.40 per secret-month | 0.17 | 5.20 |
| S3 backups | Example with 4.5 GB average retained storage and 18,000 WAL PUT requests | 0.023 per GB-month and 0.005 per 1,000 PUT requests | 0.01 | 0.19 |
| Total | | | 10.31 | 313.87 |

A month has 730 hours.
The example excludes growth. Each additional 100 GB retained for a month adds 2.30 USD at the table rate, plus requests. Count base backups, WAL, artifact copies, legacy and noncurrent versions, markers and incomplete parts. Storage can grow without a fixed ceiling even with a bounded recovery window. Recalculate from measured inventory and growth before approval.
The account setup bills the hosted zone at 0.50 USD per month and the state bucket's storage, a few cents per month.

The production API setting adds:

| Service | Resources | Assumed price | Per day (USD) | Per month (USD) |
| --- | --- | --- | ---: | ---: |
| EC2 and EBS | One `t3.micro` with standard credits and an 8 GiB gp3 volume | 0.0104 per hour and 0.08 per GiB-month | 0.27 | 8.23 |
| CloudWatch Logs | Audit and authenticator logs, assuming 0.5 GB per day | 0.50 per GB ingested, storage for seven days | 0.25 | 7.70 |

The log volume depends on the API traffic; check the log group's ingestion in the first days.

### Measured Costs

From the repository root, use the provisioning operator with an explicit account, environment and UTC interval. Choose the interval from independent evidence of continuous operation. The inclusive start and exclusive end must enclose at least seven complete UTC days for cost qualification.

```sh
TROVE_ENVIRONMENT="$ENVIRONMENT" TroveInfrastructure/aws/account/aws-operator.sh \
  python3 -B TroveInfrastructure/tools/report_aws_cost.py \
  --environment "$ENVIRONMENT" --expected-account "$ACCOUNT" \
  --start "$START_DATE" --end "$END_DATE" \
  --estimates "${REVIEWED_ESTIMATES_JSON:?Set the reviewed estimates JSON path}"
```

Omit the `--estimates` option to report costs without a comparison. The local JSON comparison file contains `first_stage_monthly_usd` (a positive decimal string) and `daily_usd_by_service` (an object mapping exact Cost Explorer SERVICE names to nonnegative decimal strings). Use reviewed values for the actual sizing and spend stage. Aggregate the estimate's resource lines into the corresponding billing services explicitly, including shared costs. Keep the reviewed file and its rationale with the evidence.

The report reads daily USD UnblendedCost for the expected account, using the stop budget's cost basis. It excludes the `Credit` and `Refund` record types with exact matching, so these amounts cannot reduce the observed cost or projection. It requires explicit SERVICE grouping on every Cost Explorer page, reports estimated days and missing daily evidence, and refuses duplicate or invalid evidence. Missing days or days with neither a service group nor an explicit zero total produce a partial report, omit the projection and comparison, and exit with status 1. A complete interval permits a projection using 730 hours per month. Estimated charges and late entries can still change that projection. When a comparison is supplied, deviations greater than 25 percent in either direction and unexpected services require explanation. A service absent from the returned groups is identified separately and is compared as zero when daily evidence is complete.

Account-wide charges can include other environments, persistent resources and services. The report establishes neither uptime nor tag attribution. Record the complete running interval, active project and environment cost allocation tags, any shared or nonrecurring charges, explanations for deviations and the owner's review separately before accepting the measured cost and projected spend.

## Deployment Removal

### Persistent Environment Resources

The two existing OpenTofu roots and backend keys own the infrastructure and the cluster configuration.
The `terraform/aws` root protects the artifact and backup buckets and their public access blocks, encryption and policies, the backup versioning and lifecycle configuration, and the managed Secrets Manager containers with `prevent_destroy`.
Both buckets disable forced deletion. The artifact bucket stays unversioned. Backup versions survive runtime removal.

A full destroy or replacement of a protected resource fails during planning while its resource block and lifecycle rule are present.
Before applying infrastructure changes, review the complete plan for persistent resource address changes, replacements, missing configurations, policy removal or weakened settings. Removing a resource block also removes its lifecycle protection. Out-of-band deletion and retention changes require separate controls.
While the runtime is open, an ordinary plan may change persistent resources only as follows:

- retag the buckets and secrets, change a secret's deletion window, or add a missing secret;
- update a bucket policy to exactly the statements that `tools/verify_aws_runtime_plan.py` expects. A release that changes a policy, for example for another backup workload role, changes `verify_fenced_document` and `storage.tf` together. The infrastructure plan of that release comes before its refresh and cluster plans;
- restore the public access blocks, the encryption or a bucket policy to the expected values after a change outside OpenTofu.

Every other change is refused, including a secret's description, resource policy, encryption key and replicas. A plan also refuses other drift of a persistent resource, such as suspended backup versioning, a changed lifecycle rule or a policy on a secret. Investigate the change, restore the applied value with the AWS CLI as the provisioning role, and create a new plan. While the runtime is fenced or disabled, every drift of a persistent resource is restored this way.
`runtime_enabled` controls the replaceable AWS resources and defaults to `true`. Runtime resources keep their original OpenTofu addresses and runtime outputs are absent while it is disabled. The AWS cluster configuration refuses to operate against that state. While access is fenced it also refuses normal Argo CD, site and root Application installation; cluster removal can still use the provisioning role.
`runtime_access_fenced` defaults to `false`. Setting it to `true` removes the public A record and the deployment function's EKS access entry and restricts artifact and backup writes and deletions to the provisioning role. The bucket policies remain attached and the provisioning role retains cluster administration.
Do not use targeted plans or state changes to circumvent this protection.

### Runtime Rebuild

A rebuild removes the cluster and its network and creates them again. It keeps the account setup, the backend keys, the buckets, the secret values and the stored certificate. The site is offline from step 1 to step 8. With bounded recovery both databases are restored from their archives. With disposable recovery the data is lost, and [Disposable Fixtures](#disposable-fixtures) lists the different steps.

Run each plan separately, review its full contents, cost and receipt, and obtain approval before running its apply command. Runtime teardown retains the existing storage and secret charges. Budgets and account-level spend stops remain in force. A stopped environment requires explicit recovery before any rebuild step that depends on its controllers or blocked permissions.

#### Rebuild Preparation

Use these two checkouts. They are the same one when the rebuild does not change the version.

| Steps | Checkout | Reason |
| --- | --- | --- |
| 1 to 4 | The commit in `configuration_revision` of the descriptor, whose configuration is applied | The fence and the removal accept no other change of the infrastructure, and the site values of the running site belong to that configuration. The application can run a different revision. |
| 5 to 8 | The reviewed new version | Its infrastructure and its published candidate are created. |

Leave the descriptor and the running candidate as they are until step 5. The operator directory with both data directories serves both checkouts.

Steps 5 to 8 run the published candidate of the new version. The candidate that runs before the rebuild cannot serve there, because the site patches of the new version can name resources that its manifests lack. The rebuild applies the cluster configuration of the new version itself, so [Changed Cluster Configuration](#changed-cluster-configuration) does not apply.

The rebuild commands do not check the daily backup window. Start the outage, sub-step 3 of step 1, after 04:30 UTC, so that the steps up to sub-step 5 of step 7 end before the next window starts at 02:45 UTC, or plan the outage to end before 02:45 UTC. The base backups at 03:00 and 03:15 UTC and the artifact copy at 04:00 UTC then run neither during `close`, the switch of the last WAL segment nor the restore. A backup can run longer than its window, so sub-step 1 of step 1 also checks that none runs. The backup alert at 06:00 UTC can send a message while the new databases of step 7 have no completed base backup yet; investigate every other message.

When `aws/account` differs between the two versions, an account administrator updates the account stack from `aws/account` of the new version before step 1 and verifies it, as under [Account Setup](#account-setup). Options that are not given keep the values of the previous run:

```bash
bash setup-account.sh --account ACCOUNT --environment ENVIRONMENT --region REGION
bash setup-account.sh --verify --account ACCOUNT --environment ENVIRONMENT --region REGION
```

Automatic deployments must not reach the environment during the rebuild. This needs a hold when a push or a release can start a deployment to the environment, which is the case when the Build and Test or Release workflow of `main` contains the Deploy job. A repository administrator then reads the variable before the new version's candidate is published. Only when it is `true`, the administrator sets it to `false` and waits for a running deployment to end. Record whether it was changed as `DEPLOYMENT_HELD`, `yes` or `no`, and set that value in the operator shell; only `yes` turns it on again later. Candidates are still published. Without such a workflow the variable stays as it is and `DEPLOYMENT_HELD` is `no`. In both cases nobody starts a manual Build and Test run with `deploy` for the environment until the rebuild has ended.

```bash
gh variable get TROVE_DEPLOYMENT_ENABLED --repo SchmiedmayerLab/Trove
gh variable set TROVE_DEPLOYMENT_ENABLED --repo SchmiedmayerLab/Trove --body false
DEPLOYMENT_HELD=yes
```

Publish the candidate of the new version without deploying it, before step 1. Set `SITE` to the absolute path of the descriptor; the operator shell uses the same value. `COMMIT` is the full commit of the second checkout, and `BRANCH` a branch that contains it and that the `image-publication` environment admits. Publication needs the repository variable `TROVE_CANDIDATE_PUBLICATION_ENABLED` set to `true`. After the approval of the publication and once the run's job Publish the Verified Candidate has succeeded, set `PUBLICATION_RUN` to the run ID that the list shows, download the candidate of that run and save its `candidate.json` next to the descriptor under a name with the commit and the run ID. The commands refuse a candidate of another commit or run and an existing file, so the running candidate stays:

```bash
SITE=ABSOLUTE_DESCRIPTOR_PATH COMMIT=FULL_COMMIT BRANCH=BRANCH
gh workflow run build-and-test.yml --repo SchmiedmayerLab/Trove --ref "$BRANCH" \
  -f revision="$COMMIT" -f publish=true -f deploy=false
gh run list --repo SchmiedmayerLab/Trove --workflow build-and-test.yml --branch "$BRANCH" \
  --event workflow_dispatch --limit 1 --json databaseId,status,url
PUBLICATION_RUN=RUN_ID
DOWNLOAD="$(mktemp -d)"
gh run download "$PUBLICATION_RUN" --repo SchmiedmayerLab/Trove --name Trove-Published-Candidate --dir "$DOWNLOAD"
NEW_CANDIDATE="$(dirname "$SITE")/candidate-$COMMIT-$PUBLICATION_RUN.json"
jq -e --arg commit "$COMMIT" --arg run "$PUBLICATION_RUN" '.sourceRevision == $commit and (.run | tostring) == $run' \
  "$DOWNLOAD/candidate.json" && [ ! -e "$NEW_CANDIDATE" ] &&
  install -m 600 "$DOWNLOAD/candidate.json" "$NEW_CANDIDATE" && shasum -a 256 "$NEW_CANDIDATE" ||
  { echo "Refused: another commit or run, or $NEW_CANDIDATE exists."; false; }
```

Record the SHA-256, and review the candidate and its manifests as under [Deploy Workflow](#deploy-workflow). Step 7 names `NEW_CANDIDATE` in the descriptor.

Set `CANDIDATE` to the absolute path of the `candidate.json` of the running deployment: the file that the descriptor's `candidate` names, or, when a deployment ran since it was recorded, that deployment's publication evidence saved next to the descriptor under a new name. `NEW_CANDIDATE` stays separate. The setup command reads the running commit from the first checkout, so fetch it there without changing the working tree, which stays at `configuration_revision`. The second command must succeed:

```bash
git -C FIRST_CHECKOUT fetch origin
git -C FIRST_CHECKOUT cat-file -e "$(jq -er .sourceRevision "$CANDIDATE")^{commit}"
```

With the private API setting, open the [setup connection](#planning-and-applying) with the present descriptor now and keep it open to the end of step 3, because the setup command opens none while the runtime is fenced. When it ends during the fence, open the forward with `./aws-operator.sh bash -c "$(output -raw port_forward_command)"` in the operator shell.

Bring the descriptor up to date with the running site before the operator shell reads it. From `TroveInfrastructure` of the first checkout, [record a deployment](#recording-a-deployment) with this `CANDIDATE` when a deployment ran since the descriptor's `candidate` was recorded, and [record a renewal](#recording-a-renewal) when the certificate was renewed since. Then copy the descriptor to `site-before-rebuild.json` in `WORK`, once `WORK` exists below. [Abandoning a Rebuild](#abandoning-a-rebuild) relies on this state of the descriptor, which stays unchanged until step 5.

A bounded rebuild restores the databases of the running commit under the new version, so both must have the same database schema sources, the paths that the Deploy workflow checks. From the root of the second checkout, after `git fetch`, the following command must print nothing:

```bash
git diff --stat "$(jq -er .sourceRevision "$CANDIDATE")" "$COMMIT" -- \
  TroveServer/Sources/TroveServer/Migrations TroveInfrastructure/database-operator
```

When it prints a change, do not start the rebuild. The [Development Database Reset](#development-database-reset) deploys such a version when its preflight passes, which requires that the infrastructure plan changes nothing but the archive generation. A version that needs both infrastructure changes and a schema reset has to be split into compatible revisions, or needs a separately reviewed procedure, before the outage.

Open the [operator shell](#operator-shell) in the first checkout. `infra`, `output`, `kubectl`, `aws` and `recover` come from there. Add:

```bash
cluster_mode() {
  local mode="$1"; shift
  TF_DATA_DIR="$OPERATOR_DIR/data-aws-cluster" ./tofu-operator.sh ../../terraform/aws-cluster "$mode" \
    --infrastructure-data-dir "$OPERATOR_DIR/data-aws" "$@"
}
runtime_off() { infra --cluster-data-dir "$OPERATOR_DIR/data-aws-cluster" "$@"; }
keep() { declare -p "$@" >> "$WORK/values.sh"; }

WORK="$OPERATOR_DIR/rebuild-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -m 700 "$WORK"
AWS_VARS="$WORK/aws.tfvars.json" CLUSTER_VARS="$WORK/aws-cluster.tfvars.json"
SOURCE_GENERATION="$(output -raw archive_generation)"
FORMER_GENERATION="$(output -raw certificate_publisher_generation)"
CERTIFICATE_ARN="$(output -raw certificate_secret_arn)"
CERTIFICATE_VERSION="$(aws secretsmanager list-secret-version-ids --secret-id "$CERTIFICATE_ARN" \
  --query "Versions[?contains(VersionStages, 'AWSCURRENT')].VersionId" --output text)"
keep WORK AWS_VARS CLUSTER_VARS SOURCE_GENERATION FORMER_GENERATION CERTIFICATE_ARN CERTIFICATE_VERSION
keep SITE COMMIT PUBLICATION_RUN NEW_CANDIDATE DEPLOYMENT_HELD CANDIDATE
cp -p "$SITE" "$WORK/site-before-rebuild.json"
```

Each rebuild attempt gets a new `WORK`; only a resumed, interrupted attempt uses its earlier one. `keep` appends the values to `values.sh` in `WORK`, and the later steps keep the values they choose the same way. The outputs of the runtime are absent after step 4, so these values come only from here. A new shell, for example on another day, needs the operator shell of the checkout of its step, the functions of this section and of sub-steps 6 and 7 of step 1, then `WORK` set to the same directory and `. "$WORK/values.sh"`. `CERTIFICATE_VERSION` must be one identifier. The receipt of a plan binds the two backends and the state evidence read from the peer, and the operator repeats those checks before apply.

`AWS_VARS` and `CLUSTER_VARS` are the variable files of the two roots. Setup keeps the file of each stage as `site.tfvars.json` in its record folder `STAGE-ID` below the operator directory, and a completed apply leaves `apply-completed` there. Set `AWS_RECORD` to the folder of the last applied `infrastructure` or `refresh` stage and `CLUSTER_RECORD` to that of the last applied `cluster` stage. After a [reset](#development-database-reset), use `reset-GENERATION/preflight-aws` for `AWS_RECORD`; it holds an earlier archive generation, which the command corrects. When `terraform/aws` was applied by hand since then, as in an earlier rebuild, write the variables of that apply as JSON, with the same names as in the setup file, to `site.tfvars.json` in a new folder and use this folder. The unchanged plan below decides: a folder is right when its file, after the generation correction, gives no change. `CANDIDATE` is the running candidate set above; `CLUSTER_RECORD` does not name it when a later commit was deployed automatically.

```bash
AWS_RECORD=RECORD_FOLDER CLUSTER_RECORD=RECORD_FOLDER
keep AWS_RECORD CLUSTER_RECORD
```

```bash
jq --arg generation "$SOURCE_GENERATION" '.archive_generation = $generation' \
  "${AWS_RECORD:?}/site.tfvars.json" > "$AWS_VARS"
jq --arg generation "$SOURCE_GENERATION" --slurpfile candidate "${CANDIDATE:?}" '
  .archive_generation = $generation | .certificate_serving_ready = true | .public_access = false |
  .certificate_candidate = ($candidate[0] | {
    revision: .sourceRevision, server_digest: .images.server.digest, web_digest: .images.web.digest,
    fhir_validator_digest: .images.validator.digest, document_extractor_digest: .images.authoring.digest,
    fhir_validator_identity: .validatorIdentity})' \
  "${CLUSTER_RECORD:?}/site.tfvars.json" > "$CLUSTER_VARS"
infra plan -var-file="$AWS_VARS" -out="$WORK/unchanged.tfplan"
```

The last plan must show no change. A change means that the file or the checkout does not match the applied configuration. This plan covers only the infrastructure root, its backend and `AWS_VARS`. The cluster backend and `CLUSTER_VARS` are first used by the closing plan of sub-step 3 of step 1, which is reviewed for them.

Run the [Restore Check](#restore-check) in this shell before step 1, unless one passed in the last seven days on the archives of `SOURCE_GENERATION`. Step 7 restores from the same archives. Remove the restore clusters and their volumes before step 1, because the cluster checks refuse additional databases.

#### Rebuild Steps

1. Close the site and make the archives and the certificate final.

   1. Check the site before the outage. These commands change nothing. The unchanged plan of the preparation has already checked the infrastructure backend, its state and the persistent resources.

      ```bash
      aws sts get-caller-identity --query '[Account, Arn]' --output text
      output -raw hostname
      curl -sS "https://$TROVE_HOSTNAME/api/v0/revision"
      kubectl get application -n argocd root-aws \
        -o jsonpath='{.spec.source.targetRevision}{"\n"}{.spec.source.kustomize.commonAnnotations}{"\n"}'
      jq '{sourceRevision, digests: (.images | map_values(.digest)), validatorIdentity}' "$CANDIDATE"
      kubectl get cluster -n trove trove-db keycloak-db \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}{end}'
      kubectl get backups -n trove
      kubectl get cronjob -n trove trove-artifact-backup -o jsonpath='{.status.lastSuccessfulTime}{"\n"}{.status.active}{"\n"}'
      keyrings="s3://$(output -raw backup_bucket)/keyring-versions/"
      aws s3 cp "$keyrings$(aws s3 ls "$keyrings" | tail -1 | awk '{print $4}')" - | jq .VersionIdsToStages
      aws secretsmanager describe-secret --secret-id "$(output -raw source_identity_keyring_secret)" --query VersionIdsToStages
      ./aws-operator.sh python3 -B ../../tools/report_aws_cost.py --environment "$TROVE_ENVIRONMENT" --expected-account "$ACCOUNT" \
        --start "$(date -u +%Y-%m-01)" --end "$(date -u +%Y-%m-%d)"
      ```

      The identity names `ACCOUNT` and the role `trove-ENVIRONMENT-deployer`, and the output names `TROVE_HOSTNAME`. The revision endpoint reports only the commit, which must be the `sourceRevision` of `CANDIDATE`. The root Application's revision and annotations must name that commit, the digests and the validator identity of `CANDIDATE`. Both databases show `True`, each has a `completed` base backup from the last 26 hours, and no Backup is in a running phase as listed under [Backups](#backups). The artifact copy succeeded after its last scheduled time, 04:00 UTC, and no copy runs, so the second line is empty. The newest keyring record has the same current version as the secret. The cost report covers the month up to today and is compared with the budget, as under [Measured Costs](#measured-costs); on the first day of a month, use the previous month. Tell the users of the site when the outage starts; sub-step 3 ends uploads and imports with public access.
   2. Verify the certificate as under [Certificate Verification](#certificate-verification) and note the printed fingerprint as `CERTIFICATE_FINGERPRINT`. First list the versions of the store with their staging labels, which shows no certificate value. The history must be settled: only `AWSCURRENT` on one version and at most `AWSPREVIOUS` on another, as `settled_history` in the setup command requires, because the end of the registration in step 4 refuses every other label. Investigate another label, for example a failed publisher run, while the publisher can still reconcile it. When `AWSCURRENT` is no longer `CERTIFICATE_VERSION`, the certificate was renewed since the preparation: [record the renewal](#recording-a-renewal) from `TroveInfrastructure`, copy the descriptor again to `site-before-rebuild.json` in `WORK`, set `CERTIFICATE_VERSION` to the new version and `keep` it, then run this sub-step again. `TRUST_ROOTS` is the file that `certificate.trust_roots` in the descriptor names, relative to the descriptor's directory unless it is absolute.

      ```bash
      aws secretsmanager list-secret-version-ids --secret-id "$CERTIFICATE_ARN" \
        --query 'Versions[].[VersionId, VersionStages]' --output json
      echo "$CERTIFICATE_VERSION"
      TRUST_ROOTS="$(jq -er .certificate.trust_roots.path "$SITE")"
      [[ "$TRUST_ROOTS" = /* ]] || TRUST_ROOTS="$(dirname "$SITE")/$TRUST_ROOTS"
      CERTIFICATE_FINGERPRINT=
      ./kubectl-operator.sh "$KUBECONFIG" python3 -B ../../tools/verify_aws_certificate.py --environment "$TROVE_ENVIRONMENT" \
        --arn "$CERTIFICATE_ARN" --version "$CERTIFICATE_VERSION" --hostname "$TROVE_HOSTNAME" --trust-roots "${TRUST_ROOTS:?}" \
        --publisher-role-id "$(output -raw certificate_publisher_role_id)" > "$WORK/certificate.txt" &&
        ./kubectl-operator.sh "$KUBECONFIG" bash ../../tools/platform-check/tls-check.sh "$TROVE_HOSTNAME" > "$WORK/tls-check.txt" &&
        kubectl get certificaterequests -n trove > "$WORK/certificate-requests.txt" &&
        fingerprint="$(sed -n 's/.*leaf SHA-256 \([0-9a-f]\{64\}\)$/\1/p' "$WORK/certificate.txt")" && [ -n "$fingerprint" ] &&
        served="$(printf %s "$fingerprint" | tr a-f A-F | sed 's/../&:/g; s/:$//')" &&
        [ "$(grep -E '^(Outside, Traefik|Backend deploy/(trove-server|trove-web|keycloak):[0-9]+):' "$WORK/tls-check.txt" |
          grep -ci "Fingerprint=$served")" -eq 4 ] &&
        issued="$(kubectl get secret -n trove trove-main-tls-issued -o jsonpath='{.data.tls\.crt}' | base64 -d |
          openssl x509 -noout -sha256 -fingerprint)" && [ "${issued#*=}" = "$served" ] &&
        CERTIFICATE_FINGERPRINT="$fingerprint" && keep TRUST_ROOTS CERTIFICATE_FINGERPRINT
      cat "$WORK/certificate.txt" "$WORK/tls-check.txt" "$WORK/certificate-requests.txt"
      echo "CERTIFICATE_FINGERPRINT=${CERTIFICATE_FINGERPRINT:-not set, stop the rebuild}"
      ```

      The commands are joined with `&&`, so each must succeed, and no pipeline hides a failure. The verifier compares the stored version with the registration, the publisher identity and the serving Secret with its annotations. The comparison proves that Traefik and the server, web and Keycloak backends serve the verified fingerprint. Read the rest of the `tls-check.sh` output as well: a route answer that is not `200`, or a failed read, also stops the rebuild. The files in `WORK` keep the outputs and the list of CertificateRequests. When `CERTIFICATE_FINGERPRINT` is not set, a check failed or a fingerprint is missing or different; stop the rebuild before sub-step 3.

      The last comparison reads only the public certificate of the issuance Secret `trove-main-tls-issued`, which cert-manager renews. When it differs, a renewal waits for publication: wait until the publisher has stored it, record the renewal as above and run this sub-step again, before sub-step 3. The publisher keeps running until sub-step 7 suspends it, so plan the rebuild well before the `renewalTime` that `tls-check.sh` prints.

   3. Stop the public consumers while the archive generation is still the earlier one. The site then has the [internal state](#archive-generations), which keeps Keycloak and the server configuration that `close` needs. This comes first, because `recover close` holds automated sync and a later cluster plan reaches no workload.

      ```bash
      cluster_mode --close-public-access plan -var-file="$CLUSTER_VARS" -out="$WORK/close.tfplan"
      ```

      This is the first plan with the cluster backend and `CLUSTER_VARS`. The plan verifier requires the backend key `aws-cluster/terraform.tfstate` in the environment's state bucket. Review the site values in the plan. With bounded recovery, closing to the internal state changes `public_access` from `true` to `false` and adds `../components/consumers-internal` to `infrastructure_components` and `apps_components`. For disposable fixtures, which close completely, `apps_overlay` becomes `closed`, `certificate_publisher_suspended` becomes `true`, `infrastructure_components` gets `../components/consumers-closed`, and `apps_components` becomes empty. The plan also updates the root Application and the certificate activation marker, which records `CANDIDATE` when a later commit was deployed automatically. Every other site value must stay unchanged; another change means that `CLUSTER_RECORD` or `CANDIDATE` does not match the applied configuration. `require_cluster_change` in [`run_aws_procedure.py`](tools/run_aws_procedure.py) derives the same site values for the internal and closed states of a reset.

      After approval, run

      ```bash
      cluster_mode --close-public-access apply "$WORK/close.tfplan"
      ```

      Wait until the routes, the Traefik Service and its load balancer are gone:

      ```bash
      kubectl get ingressroute,service -n trove
      aws elbv2 describe-load-balancers --region "$REGION" --query 'LoadBalancers[].LoadBalancerArn'
      ```

   4. Choose the new archive generation and write it into both variable files. Plan the infrastructure. The plan changes only the output `archive_generation`.

      ```bash
      ARCHIVE_GENERATION="$(uuidgen | tr A-F a-f)"
      keep ARCHIVE_GENERATION
      for file in "$AWS_VARS" "$CLUSTER_VARS"; do
        jq --arg generation "$ARCHIVE_GENERATION" '.archive_generation = $generation' "$file" > "$file.new" && mv "$file.new" "$file"
      done
      infra plan -var-file="$AWS_VARS" -out="$WORK/generation.tfplan"
      ```

      After approval, run

      ```bash
      infra apply "$WORK/generation.tfplan"
      ```

   5. Record the accounts and stop the remaining writers. Add `--previous-records` with the records directory of the earlier generation when a database came from an earlier restore. On a runtime whose own recovery was refused, leave `--previous-records` out and confirm the printed token; its archives do not become the source. When `SOURCE_GENERATION` came from a reset, no records of a restore belong to it, so leave the option out. `close` then prints a `--confirm TOKEN` when a database was created from an earlier archive, or its archive holds the history of a restore, for example a `keycloak-db` that the reset kept from an earlier rebuild. Review the listed databases and repeat the command with the token.

      ```bash
      CLOSE_RECORDS="$OPERATOR_DIR/records-$ARCHIVE_GENERATION-close"
      install -d -m 700 "$CLOSE_RECORDS"
      keep CLOSE_RECORDS
      RECORDS="$CLOSE_RECORDS" recover close --cluster both
      ```

   6. Archive the last WAL segment of both databases, so that the restored data matches the closed environment. Repeat the second query until `last_archived_wal` is the segment that the first one printed, or a later one.

      ```bash
      query() {
        kubectl exec -n trove "$(kubectl get pod -n trove -l "cnpg.io/cluster=$1,cnpg.io/instanceRole=primary" -o name)" \
          -c postgres -- psql -U postgres -At -c "$2"
      }
      for database in trove-db keycloak-db; do query "$database" 'SELECT pg_walfile_name(pg_switch_wal())'; done
      for database in trove-db keycloak-db; do
        query "$database" 'SELECT last_archived_wal, last_archived_time, last_failed_wal, last_failed_time FROM pg_stat_archiver'
      done
      ```

   7. Suspend the certificate publisher, wait until none of its Jobs is active, and close the store with the provisioning-only policy. The comparison must print nothing.

      ```bash
      store_policy() {
        python3 ../../tools/certificate_publisher_identity.py --arn "$CERTIFICATE_ARN" --environment "$TROVE_ENVIRONMENT" "$@" \
          > "$WORK/store-policy.json" || return
        jq . "$WORK/store-policy.json"
      }
      install_store_policy() {
        aws secretsmanager put-resource-policy --region "$REGION" --secret-id "$CERTIFICATE_ARN" \
          --resource-policy "file://$WORK/store-policy.json" --block-public-policy
        aws secretsmanager get-resource-policy --region "$REGION" --secret-id "$CERTIFICATE_ARN" \
          --query ResourcePolicy --output text | jq -S . | diff - <(jq -S . "$WORK/store-policy.json")
      }
      kubectl patch cronjob trove-certificate-publisher -n trove --type merge --patch '{"spec": {"suspend": true}}'
      kubectl get jobs -n trove
      aws secretsmanager list-secret-version-ids --secret-id "$CERTIFICATE_ARN" \
        --query 'Versions[].[VersionId, VersionStages]' --output json
      echo "$CERTIFICATE_VERSION"
      store_policy --closed
      ```

      The version list must be the one of sub-step 2, with `AWSCURRENT` on `CERTIFICATE_VERSION`. If it differs, install no policy and stop: the public endpoints are gone, so the new version cannot be verified in this runtime. Report it. Otherwise, after approval of the printed policy, run

      ```bash
      install_store_policy
      ```
   8. Keep the list of Backups and Jobs, which the removal deletes, in `WORK`. The archives, the backup bucket, `CLOSE_RECORDS` and the database volumes are the recovery copies and stay where they are.

      ```bash
      kubectl get backups -n trove -o json > "$WORK/backups.json"
      kubectl get jobs,cronjobs -n trove -o wide > "$WORK/jobs.txt"
      ```

2. Fence the runtime. This transition permits only the removal of the public DNS record and of the deployment function's access entry, and two bucket policy updates. It is refused while the state differs from AWS, for example because it lacks the readback of a new role's policy. An ordinary apply records the readback. Without one, first review and apply a `-refresh-only` plan with `runtime_access_fenced = false`.

   ```bash
   infra plan -var-file="$AWS_VARS" -var=runtime_enabled=true -var=runtime_access_fenced=true -out="$WORK/fence.tfplan"
   ```

   After approval, run

   ```bash
   infra apply "$WORK/fence.tfplan"
   ```

   Verify that the artifact and backup policies restrict writes to provisioning, that public DNS and the deployment function's cluster access are removed, and that `kubectl get nodes` still answers. DNS removal does not revoke cached names, direct load balancer access or existing sessions. Sub-steps 3 and 5 of step 1 have already stopped the public routes, the server, the artifact cleanup and Keycloak, and the sign-in reset of step 7 ends the earlier sessions.

3. Record the database volumes and remove the Argo CD applications while the cluster API and its controllers work.

   ```bash
   kubectl get persistentvolume -o custom-columns=CLAIM:.spec.claimRef.name,VOLUME:.spec.csi.volumeHandle,POLICY:.spec.persistentVolumeReclaimPolicy | tee "$WORK/volumes.txt"
   cluster_mode --cluster-teardown plan -destroy -var-file="$CLUSTER_VARS" -out="$WORK/cluster-off.tfplan"
   ```

   After approval, run

   ```bash
   cluster_mode --cluster-teardown apply "$WORK/cluster-off.tfplan"
   ```

   Before step 4, no Service of type `LoadBalancer`, no load balancer in the network and no DNS validation record may be left. The load balancer controller and cert-manager remove theirs only while they run, so delete a remaining Traefik Service or Certificate now. Each command waits at most five minutes for the controller. The Certificate is `trove-rehearsal-tls-cert` in `tlsrehearsal` and `trove-main-tls-cert` elsewhere. Keep the volumes and snapshots. They remain recovery sources until the restoration is verified and their individual disposal approved. Do not use `retire delete` of [Approved Environment Retirement](#approved-environment-retirement) here; it also deletes the databases, their volumes and the artifacts and is only for permanent retirement.

   ```bash
   certificate=trove-main-tls-cert; [ "$TROVE_ENVIRONMENT" != tlsrehearsal ] || certificate=trove-rehearsal-tls-cert
   kubectl delete certificate -n trove "$certificate" --ignore-not-found --request-timeout 60s --timeout 5m
   kubectl delete service -n trove traefik --ignore-not-found --request-timeout 60s --timeout 5m
   kubectl get service,certificate,challenge --all-namespaces
   aws elbv2 describe-load-balancers --region "$REGION" --query 'LoadBalancers[].LoadBalancerArn'
   ```

4. Remove the runtime, keeping the fence. `AWS_VARS` keeps the former `certificate_publisher_generation`, because the plan verifier compares the new generation of step 5 with the last applied one.

   ```bash
   runtime_off plan -var-file="$AWS_VARS" -var=runtime_enabled=false -var=runtime_access_fenced=true -out="$WORK/runtime-off.tfplan"
   ```

   After approval, run

   ```bash
   runtime_off apply "$WORK/runtime-off.tfplan"
   ```

   The operator requires the plan-time fence precondition to pass, both bucket policy readbacks to equal their fenced configuration, and the persistent resource inventory to remain unchanged. Both cluster teardown and runtime removal recheck the live bucket policies and the absence of the hostname and deployment access entry immediately before apply. When the apply stops partway, remove what blocked it, then plan and apply this step again. AWS releases the network interfaces of the deployment function some minutes after the function, so the deletion of its security group can wait on them and outlast the one-hour session of the apply. After such a stop, wait until the interfaces are gone and plan and apply again. The repeated plan deletes exactly the runtime resources that are left. The operator checks the bucket policies again, and the deployment access entry while the cluster is left. It does not check the hostname again, because the first apply cleared the outputs with the hostname and its zone; that apply started only after the check had passed. Verify that the buckets, policies, secret containers and both backend keys survive, and record remaining volumes, snapshots and storage charges.

   Then end the registration of the stored certificate, which still names the former cluster and publisher generation. `RECORD` is a new file.

   ```bash
   RECORD="$WORK/ended-registration.json"
   keep RECORD
   end=(--end-registration --environment "$TROVE_ENVIRONMENT" --account "$ACCOUNT" --region "$REGION" --hostname "$TROVE_HOSTNAME"
        --arn "${CERTIFICATE_ARN:?}" --generation "${FORMER_GENERATION:?}" --version "${CERTIFICATE_VERSION:?}"
        --fingerprint "${CERTIFICATE_FINGERPRINT:?}" --trust-roots "${TRUST_ROOTS:?}" --record "$RECORD")
   keep end
   ./aws-operator.sh python3 -B ../../tools/bootstrap_aws_certificate.py plan "${end[@]}"
   ```

   After approval of the plan, set `APPROVAL` to its `plan_sha256` and run

   ```bash
   ./aws-operator.sh python3 -B ../../tools/bootstrap_aws_certificate.py apply "${end[@]}" --approve "${APPROVAL:?}"
   ```

   The tool requires that the cluster and every publisher role of the environment are gone, that the store has the provisioning-only policy, and that the current version, its fingerprint and the registration match. The certificate must still be valid and the registration confirmed and `ready`. It writes the registration to `RECORD` and then removes `ActiveGeneration`, `ClusterUID`, `ServingSecretUID`, `ServingBootstrap` and `BootstrapIntent`. It writes and deletes no certificate version. After an interruption, reconcile the [registration lock](#registration-lock) and repeat both commands with the same `RECORD`; the tool removes the tags that are left.

5. Create the new runtime behind the fence. Go to `TroveInfrastructure/aws/account` of the second checkout, at the reviewed commit of the new version, and run the initialization of both roots from [Operator Shell](#operator-shell) there. Compare `AWS_VARS` with `terraform/aws/variables.tf` of that version. Choose a `PUBLISHER_GENERATION` that no earlier runtime of the environment used, so also not `FORMER_GENERATION`. It has 1 to 64 ASCII letters, digits, `_` and `-`, starts with an ASCII letter or digit and is not `disabled` in any capitalization, for example `dev-20270103` for the day of the rebuild. The new `archive_generation` of step 1 stays.

   ```bash
   PUBLISHER_GENERATION=dev-YYYYMMDD
   keep PUBLISHER_GENERATION
   jq --arg generation "${PUBLISHER_GENERATION:?}" '.certificate_publisher_generation = $generation' "$AWS_VARS" > "$AWS_VARS.new" &&
     mv "$AWS_VARS.new" "$AWS_VARS"
   infra plan -var-file="$AWS_VARS" -var=runtime_enabled=true -var=runtime_access_fenced=true -out="$WORK/runtime-on.tfplan"
   ```

   After approval, run

   ```bash
   infra apply "$WORK/runtime-on.tfplan"
   infra plan -refresh-only -var-file="$AWS_VARS" -var=runtime_enabled=true -var=runtime_access_fenced=true -out="$WORK/refresh.tfplan"
   ```

   After approval, run

   ```bash
   infra apply "$WORK/refresh.tfplan"
   ```

   The second plan records the readback of the new roles, which the reopening would refuse as drift. Verify replacement role paths, trust, permissions and the new cluster issuer.

6. Open the runtime. The plan may add only the DNS record, the deployment function's access entry and the open bucket policies. The operator refuses it unless the cluster state is empty, the load balancer addresses that the preceding fenced plan created have no association, no load balancer exists in the runtime's network and, with bounded recovery, no object, version, delete marker or upload exists under the archive names of the new generation. It repeats these checks immediately before apply.

   ```bash
   runtime_off plan -var-file="$AWS_VARS" -var=runtime_enabled=true -var=runtime_access_fenced=false -out="$WORK/reopen.tfplan"
   ```

   After approval, run

   ```bash
   runtime_off apply "$WORK/reopen.tfplan"
   ```

   Then render the certificate store's policy for the new publisher role:

   ```bash
   store_policy --publisher-role-id "$(output -raw certificate_publisher_role_id)"
   ```

   After approval of the printed policy, run `install_store_policy`.

7. Start Argo CD and restore both databases.

   1. Change the descriptor as listed under [Descriptor of the New Runtime](#descriptor-of-the-new-runtime), all rows except the last two. With the private API setting, open a new [setup connection](#planning-and-applying).
   2. From `TroveInfrastructure` of the second checkout, plan and apply the stage `argocd` with the [setup command](#planning-and-applying). It writes the kubeconfig of the new cluster.
   3. Write the retained authorization, get it approved, and add it to the descriptor. In the operator shell:

      ```bash
      jq -n --arg environment "$TROVE_ENVIRONMENT" --arg account "$ACCOUNT" --arg region "$REGION" --arg hostname "$TROVE_HOSTNAME" \
        --arg arn "$CERTIFICATE_ARN" --arg generation "$(output -raw certificate_publisher_generation)" \
        --arg cluster_uid "$(kubectl get namespace kube-system -o jsonpath='{.metadata.uid}')" \
        --arg version "$CERTIFICATE_VERSION" --arg fingerprint "$CERTIFICATE_FINGERPRINT" \
        --arg publisher_role_id "$(output -raw certificate_publisher_role_id)" --slurpfile ended "$RECORD" \
        '$ARGS.named | del(.ended) | . + {authorization: "register-retained-unregistered-certificate", ended_registration: $ended[0]}' \
        > "$WORK/retained-authorization.json"
      shasum -a 256 "$WORK/retained-authorization.json"
      ```

      The file contains exactly these fields. `ended_registration` is the complete content of `RECORD`. It is required when a publisher wrote the current version, and accepted otherwise.
   4. Plan and apply `cluster-closed`, `candidate-staging`, `certificate-registration`, `certificate-issuance` and `cluster` in this order. `cluster-closed` creates the databases from the end of their earlier archives. `certificate-registration` pauses the controllers itself. `cluster` leaves the site in the [internal state](#archive-generations), because the descriptor has no `activation_evidence`. Retained secrets need no `credentials` or `external-credentials` stage. Each cluster stage compares every configured external credential source with its secret, so the Keychain items that `external_credentials` in the descriptor names must be present.
   5. Finish the restore in the operator shell, with a new empty records directory. The new Keycloak already runs on restored data, so it is no source for a sign-in record, and the record of step 1 is copied. Without that record, pass `--without-sign-in-record` to `close`.

      ```bash
      RECORDS="$OPERATOR_DIR/records-$ARCHIVE_GENERATION"
      install -d -m 700 "$RECORDS"
      keep RECORDS
      install -m 600 "$CLOSE_RECORDS/sign-in-record.json" "$RECORDS/"
      recover close --cluster both
      recover restore
      recover sign-in-reset
      recover reconcile
      recover verify
      recover open
      ```

      `close` adopts the restored databases and `restore` deletes nothing. When the source generation itself came from a restore, `close` also requires its records with `--previous-records`, or the printed `--confirm TOKEN` when they are lost. When the source generation came from a reset, review a printed token as in sub-step 5 of step 1. Here `open` waits for earlier access tokens and turns automated sync on, but starts no server.

8. Write the [activation record](#reviewed-authority-records) from the data authority record, get it approved and add `activation_evidence` with the printed SHA-256 to the descriptor.

   ```bash
   jq --arg cluster_uid "$(kubectl get namespace kube-system -o jsonpath='{.metadata.uid}')" \
     --arg serving_uid "$(kubectl get secret trove-main-tls-secret -n trove -o jsonpath='{.metadata.uid}')" \
     --arg proof "$RECORDS/data-authority.json" --arg digest "$(shasum -a 256 "$RECORDS/data-authority.json" | cut -d' ' -f1)" \
     --slurpfile authority "$RECORDS/data-authority.json" '
     {schema_version: 1, account, environment, region, hostname, authorization: "activate-consumers",
      archive_generation: .site.archive_generation, candidate_sha256, custody_evidence_sha256: .custody_evidence.sha256,
      certificate: {arn: .certificate.store_arn, generation: .certificate.generation, version: .certificate.current_version,
                    leaf_sha256: .certificate.leaf_sha256, cluster_uid: $cluster_uid, serving_secret_uid: $serving_uid},
      data_authority: {mode: $authority[0].mode, proof: {path: $proof, sha256: $digest}}}' "$SITE" > "$WORK/activation.json"
   shasum -a 256 "$WORK/activation.json"
   ```

   Then plan and apply the `cluster` stage again. Outside `dev`, this apply requires a terminal. It starts the server and opens public access. Return to `TroveInfrastructure/aws/account` and verify the site as under [Deployment Verification](#deployment-verification), with `"$NEW_CANDIDATE"` in place of `candidate.json` in the [Argo CD](#argo-cd) check.

   Then write the [evidence record](#evidence-record). Every input and output is a file in `WORK`, because the setup command refuses a checkout with untracked files. Write the output of each check to `WORK` and one line for it in `$WORK/index.tsv`, one per section of [Deployment Verification](#deployment-verification), named `argo-cd`, `workload-identity`, `databases`, `network-policies` and `tls-routes`, and write the remaining entries to `$WORK/entries.json`. An operator rebuild has no deployment run, so `--approvals` takes the approvals of the publication run. `argo-cd` is the release check, because it compared the running commit and digests with the candidate.

   ```bash
   gh api "repos/SchmiedmayerLab/Trove/actions/runs/$PUBLICATION_RUN/approvals" > "$WORK/approvals.json"
   python3 ../../tools/record_deployment_evidence.py --environment "$TROVE_ENVIRONMENT" --candidate "$NEW_CANDIDATE" \
     --release-check argo-cd --approvals "$WORK/approvals.json" --checks "$WORK/index.tsv" \
     --configuration "site configuration=$SITE" --entries "$WORK/entries.json" --output "$WORK/aws-$TROVE_ENVIRONMENT.json"
   ```

   Commit the record to `TroveInfrastructure/evidence/aws-ENVIRONMENT.json` from another working copy through a pull request.

   When `DEPLOYMENT_HELD` is `yes`, a repository administrator turns automatic deployments on again:

   ```bash
   gh variable set TROVE_DEPLOYMENT_ENABLED --body true
   ```

9. Delete the former database volumes, which `volumes.txt` of step 3 lists, once the site has passed the verification of step 8. Get the deletion of each volume approved, check that it is `available`, and delete it by its identifier:

   ```bash
   aws ec2 describe-volumes --region "$REGION" --volume-ids VOLUME_ID --query 'Volumes[].[VolumeId, State, Size]' --output text
   aws ec2 delete-volume --region "$REGION" --volume-id VOLUME_ID
   ```

#### Abandoning a Rebuild

Before sub-step 3 of step 1 the site is unchanged, and the rebuild can be given up at any time. After sub-step 3 and before sub-step 4, the `cluster` stage of the setup command, run from `TroveInfrastructure` of the first checkout with `SITE`, opens the site again; review its plan as usual. Until step 5 `SITE` is the descriptor that the preparation brought up to date, as its copy `site-before-rebuild.json` in `WORK` shows, and the stage compares its candidate and certificate with the live site. From sub-step 4 on, complete the rebuild: correct the cause of a stop and repeat the step, as each step describes. A disposable site whose database was replaced, for example by a reset, after its activation record was written cannot be opened again this way, because the record names the former database; close such a site only when the rebuild will be completed. When `DEPLOYMENT_HELD` is `yes`, whoever gives up the rebuild tells a repository administrator, who sets `TROVE_DEPLOYMENT_ENABLED` back to `true` once the site is public again. The published candidate of the new version and the files in `WORK` stay.

#### Descriptor of the New Runtime

The preparation keeps the former descriptor as `site-before-rebuild.json` in `WORK`. Relative evidence paths start at the descriptor's directory. Record the SHA-256 of each referenced file.

| Field | Value |
| --- | --- |
| `configuration_revision` | The commit of the second checkout |
| `candidate`, `candidate_sha256` | The published candidate of the new version. The `argocd` stage starts at its revision. |
| `site.archive_generation` | `ARCHIVE_GENERATION` of step 1 |
| `site.recovery_bootstrap` | `{"clusters": ["trove-db", "keycloak-db"], "source_archive_generation": "SOURCE_GENERATION"}` |
| `certificate.generation` | `PUBLISHER_GENERATION` of step 5 |
| `certificate.source` | `retained` |
| `certificate.current_version`, `certificate.leaf_sha256` | `CERTIFICATE_VERSION` and `CERTIFICATE_FINGERPRINT` of step 1 |
| `certificate.first_use_job`, `first_use_job_uid`, `server_platform_record`, `server_runtime_manifest`, `legacy_cluster_uid`, `legacy_serving_secret_uid` | Remove |
| `activation_evidence`, `database_evidence` | Remove. They belong to the former databases. |
| `certificate.retained_authorization` | Path and SHA-256 of the file of step 7, after the `argocd` stage. Remove a former one before that stage. |
| `activation_evidence` | Path and SHA-256 of the new activation record, in step 8 |

`certificate.store_arn`, `certificate.trust_roots`, `credential_mode`, `custody_evidence`, `runtime_lifecycle` and `recovery_policy` stay.

`SOURCE_GENERATION` is the last generation that the site served: the last for which `open` completed or, after a first setup or a reset, `reconcile`. A generation that was closed or restored but never opened is not one. After a refused recovery it is the generation of the original archives, so replace the value of the preparation. Leave `source_archive_generation` out for archives named after the cluster alone. The plan verifier refuses a new root with only one of the two databases.

#### Disposable Fixtures

A `dev` environment with disposable recovery has no archive generation and no archives, and `recover` accepts only `verify`. The [backup section](#backups) describes this mode. The rebuild replaces the databases with empty ones. Obtain approval for the loss of all study data, accounts and artifacts before step 1. The steps differ as follows, and everything else stays.

| Step | Difference |
| --- | --- |
| Preparation | `SOURCE_GENERATION` does not exist. Leave its assignments and its name in `keep` out of the commands, so that `archive_generation` stays `null` in both files. Set `certificate_serving_ready` to `false` in `CLUSTER_VARS`, so that step 1 reaches the closed state, which also stops Keycloak and suspends the certificate publisher. Skip the Restore Check; there are no archives. |
| 1 | In sub-step 1, skip the checks of archiving, base backups, the artifact copy and the keyring record, which need the backup resources. Skip the sub-steps 4 to 6 and the `kubectl patch` of sub-step 7. |
| 3 | After the teardown, empty the artifact bucket and delete the platform inference credentials with the commands below. |
| 4 | After the removal, delete the approved volumes of `volumes.txt` individually with `aws ec2 delete-volume --region "$REGION" --volume-id VOLUME_ID`. |
| 6 | The operator has no archive names to check. |
| 7 | Leave `site.archive_generation` and `site.recovery_bootstrap` out of the descriptor. Apply the stages up to `certificate-issuance`, then run only `recover verify`, with a new `RECORDS` directory, while the site is closed. It proves that the databases and the bucket are empty. Do not run the `cluster` stage yet. |
| 8 | The activation record has `archive_generation: null` and the mode `fresh-empty`, which requires `credential_mode: "initialize"`. The `cluster` stage goes from the closed to the public state. In [Deployment Verification](#deployment-verification) the databases check expects no `ContinuousArchiving` condition, because disposable recovery has no WAL archiving; the other checks stay. |
| 9 | Skip; step 4 has deleted the volumes. |

```bash
aws s3 rm "s3://$(output -raw artifact_bucket)" --recursive
./aws-operator.sh python3 ../../tools/remove_aws_platform_credentials.py --region "$REGION" \
  --namespace "$(output -raw inference_platform_namespace)" \
  --recovery-window-days "$(output -raw secret_recovery_window_days)"
```

#### Manual Argo CD Bootstrap

For a separately approved manual Argo CD bootstrap, use `cluster plan` and `cluster apply` of the [operator shell](#operator-shell). The only partial plans allowed target `-target=helm_release.argocd` alone or followed by `-target=terraform_data.initial_revision`. Normal setup uses both. Teardown always requires a full destroy plan.

### Approved Environment Retirement

Reserve the following procedure for permanent removal of an environment. It deletes data and credentials. Inventory the retained data, secret versions, objects, volumes and snapshots, verify any required recovery copies, then obtain explicit approval of the deletion scope, protection changes and retirement plan before executing any step.
Hold automatic deployments with the repository variable `TROVE_DEPLOYMENT_ENABLED`, fence writers before removing data and keep keys while retained data still requires them. Apply the infrastructure access fence as in step 2 of Runtime Rebuild before cluster teardown. An approved retirement configuration must explicitly account for each protected resource and its safeguards before OpenTofu can remove them.

Kubernetes controllers create the load balancer, its security groups, the database volumes and the DNS-01 validation record outside the state.
Remove them while the cluster still runs, in this order:

1. Use the commands in [Runtime Rebuild](#runtime-rebuild), step 2 and step 3 up to the apply of the cluster teardown, to plan and apply the approved cluster teardown. Leave out the deletions of step 3; the retirement tool deletes the Certificate and the Service by their recorded UIDs. This removes Argo CD so it no longer recreates the applications. Applications whose resources carry the pre-delete finalizer of the Calico chart remain as objects without a controller; they go away with the cluster.
2. Delete the Certificate, so cert-manager removes the TXT record `_acme-challenge.HOSTNAME` that it created in the hosted zone.
3. Delete the Traefik Service; the controller deletes the NLB and its security groups within about a minute.
4. Stop the workloads in `trove` and delete both database Clusters while the CloudNativePG operator still runs, so that no pod keeps a volume attached. Delete the claims that are left and, once each volume is detached, the volumes. Empty only the live artifact bucket. Keep backup history until separately retired.
5. After retiring dependent data, delete the approved platform inference credentials, which the server and the database operator created outside the state.
6. Apply the separately reviewed retirement plan in `terraform/aws`.

Runtime rebuild keeps the [stored certificate](#stored-certificate) outside OpenTofu state.
It costs 0.40 USD per month while it exists. Delete it only in a separately approved retirement after verifying the exact ARN, the last version, recovery requirements and the absence of consumers and publication attempts.

[`retire_aws_environment.py`](tools/retire_aws_environment.py) performs steps 2 to 4 in the [operator shell](#operator-shell). Use it only for permanent retirement. Both of its steps require the applied infrastructure state to fence the runtime access. Its `inventory` step changes nothing. It writes a new record of the cluster, the artifact bucket of the applied infrastructure state and the UIDs of the Certificate, the Traefik Service, the database Clusters, the workloads and the claims in `trove`, with each claim's owner and each volume's claim binding, reclaim policy, CSI driver and EBS volume. The Certificate is `trove-main-tls-cert`, in `tlsrehearsal` `trove-rehearsal-tls-cert`. The inventory refuses databases other than `trove-db` and `keycloak-db`, such as a restore check, a volume whose reclaim policy is not `Retain` or that the EBS CSI driver `ebs.csi.aws.com` does not provide, and an EBS volume created for another claim. Remove or account for these under the approved scope first.

```bash
retire() {
  ./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/retire_aws_environment.py --environment "$TROVE_ENVIRONMENT" "$@"
}
retire inventory --record "$OPERATOR_DIR/retirement.json"
```

Get the printed record approved as part of the deletion scope, together with its printed SHA-256. Then delete what it lists:

```bash
retire delete --record "$OPERATOR_DIR/retirement.json" --sha256 APPROVED_SHA256
```

`delete` refuses a record with another SHA-256 or of another cluster or artifact bucket. It deletes the Kubernetes objects in the order of steps 2 to 4, each only with its recorded UID. Before each deletion, also of each EBS volume and of the bucket's objects, it compares the live objects with the record and stops when one differs or is new. Workloads that a recorded object controls, such as the Jobs of a CronJob, are the exception; they go with their owner. A recorded volume that is now bound to another claim or none, and another volume with a recorded EBS volume, also stop it. Kubernetes and EC2 cannot check and delete a volume in one step, so nobody may bind or create volumes while the retirement runs. Kubernetes removes a workload's Pods before the workload, and a claim only once no Pod uses it. Each EBS volume must be `available` or reported gone, for all volumes before the first volume deletion and for each again right before its own. Any other state, or a description without one, stops the command. It then empties the recorded artifact bucket. Every failed lookup or deletion stops it.

The verification of the cluster and the applied infrastructure state at the start has 180 seconds for all of its requests together. After it, each Kubernetes and AWS request ends after 60 seconds, and the removal of the bucket's objects may use the remaining time instead. No request starts or runs past `--timeout-seconds`, a positive number of seconds, 3600 by default. Output to the terminal has no time limit. Reading and writing the record may take 60 seconds each; keep it in the local operator directory, and `delete` refuses a record larger than 1 MiB. `delete` reads only records of format 2, which the current tool writes, and refuses a record without it. Finish an interrupted retirement with the checkout that took its inventory, or take and approve a new inventory. The credentials of `aws-operator.sh` last one hour, so a longer run fails when they expire. Resume a large removal by running `delete` again, which starts with new credentials. A volume can take a minute to detach after its pod has ended. When `delete` stops or is interrupted, look for what is left with `kubectl get cluster,pod,persistentvolumeclaim -n trove` and `kubectl describe`, for example a pod on a node that no longer answers or a CloudNativePG operator that no longer runs. Run `delete` again with the same record once the cause is removed. It accepts what is already gone, including volumes and objects that the interrupted run deleted, and removes the rest. Do not remove a finalizer by hand. Argo CD is gone after step 1, so nothing starts the workloads or the Clusters again.

Backup retirement requires a complete [inventory](tools/recovery_inventory.py) of versions, delete markers and their dependencies. Do not bulk-delete versions or markers. Stop retirement while any dependency or ownership is unresolved.

Verify the deletion inventory against the approved scope. After retiring dependent data, remove the platform inference credentials if the entire credential namespace is approved for deletion:

```bash
./aws-operator.sh python3 ../../tools/remove_aws_platform_credentials.py --region "$(output -raw region)" \
  --namespace "$(output -raw inference_platform_namespace)" \
  --recovery-window-days "$(output -raw secret_recovery_window_days)"
```

[The removal script](tools/remove_aws_platform_credentials.py) deletes secrets named `trove-ENVIRONMENT-inference-platform-` followed by a credential UUID, with the configured recovery window.
It deletes them immediately in dev, including those already scheduled for deletion, and uses seven days by default elsewhere.
It lists remaining secrets under that prefix, including those scheduled for deletion in dev, and exits with 1 when one remains.

Deleting the volumes and emptying the buckets removes study data, artifacts and their backups. Verify required recovery copies, including dependent key versions, before deleting any of them.
A bucket is not deleted while it holds objects.
Outside the dev environment, Secrets Manager keeps deleted secrets recoverable for the configured recovery window, seven days by default.
If a spend limit stage has stopped the cluster's controllers, scale the node group up after the account setup's resume step before removing these resources.
AWS removes the deployment function's network interfaces some minutes after the function, so the retirement in `terraform/aws` can wait on its security group.

After retirement, any of the following that remain keep billing:

- The hosted zone and the state bucket, which belong to the account setup.
- EBS volumes, snapshots and objects that were not deleted with the commands above.
- The TXT record `_acme-challenge.HOSTNAME` in the hosted zone if the Certificate was not deleted first; delete it in Route 53.
- The independently stored certificate `tls-certificate` until its separately approved retirement.
- The artifact and backup buckets while they hold objects, and retained Secrets Manager containers.

