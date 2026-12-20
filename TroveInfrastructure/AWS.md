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
2. The operator provisions the infrastructure and writes the secret values, as described under [Provisioning](#provisioning).
3. The operator installs Argo CD with the site values, as described under [Argo CD and Site Values](#argo-cd-and-site-values).
4. The operator sets the commit, image digests and validator identity to deploy, as described under [Revision and Image Digests](#revision-and-image-digests), and Argo CD synchronizes the cluster.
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
Protect the GitHub environment with a branch rule or required reviewers: any workflow in the repository that names an unprotected environment obtains the role.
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
Apply both OpenTofu configurations to update the DNS record and site values to the new addresses.
When a stage is reached early in a month, the remaining resources keep billing until the month ends; remove the deployment in that case.

Each run sends a report to the alert address once the address has confirmed its subscription.
A report marked incomplete names what is still running.
The provisioning role cannot change the budgets, the alerts or the function.

To recover, an account administrator runs `setup-account.sh` again with `--resume` or a higher `--budget`.
This detaches the stop policy and unblocks the deploy function; the operator then scales the node groups up.
Until then both stay blocked, also in the following month.
A budget notifies once per threshold: after `--resume` with an unchanged budget, stage 1 does not repeat in that month, and stage 2 still applies at 90 percent.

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
3. On the operator Mac, `./import-credentials.sh trove-ENVIRONMENT-aws-credentials.pem` stores the access key in the Keychain as `trove-ENVIRONMENT-aws-operator-key`.
   `TROVE_ENVIRONMENT=ENVIRONMENT ./verify-credentials.sh` assumes the provisioning role, reads the account and confirms that two calls are refused.
4. The administrator rehearses the spend limit with the dry run.
   A real stage 1 while nothing is deployed, lifted with `--resume`, confirms the function's permissions and the report email.

`--new-key` replaces the operator's access key and needs the transfer certificate again.

### Operator Access

[`aws-operator.sh`](aws/account/aws-operator.sh) runs one command with one-hour credentials of the provisioning role in its environment.
It ignores the caller's AWS configuration, credentials files and `AWS_` variables except `AWS_CA_BUNDLE`.
[`tofu-operator.sh`](aws/account/tofu-operator.sh) and [`kubectl-operator.sh`](aws/account/kubectl-operator.sh) run OpenTofu, kubectl or Helm through it, for example `./tofu-operator.sh DIRECTORY plan` or `./kubectl-operator.sh KUBECONFIG kubectl get nodes`.
The operator scripts use the environment `dev` unless `TROVE_ENVIRONMENT` names another one.

### Limits

- IAM cannot restrict the instance types of an EKS managed node group, or spot capacity that a node group or Auto Scaling group launches. The account's service quotas and the spend limit bound them.
- IAM cannot restrict the trust policy of a role. The provisioning role can create a role that another principal may assume; the boundary limits what that role can do.
- The stop binds the provisioning role. Roles it created carry the boundary and are not stopped.
- The provisioning role can start Session Manager port forwarding to instances in the region. Such a session can reach instance metadata and the credentials of instance roles.
- A cluster autoscaler that still runs can scale a node group up again within its maximum.
- After a stage, controllers in the cluster no longer run. Finalizers of load balancer Services and volume claims cannot complete, so `tofu destroy` may need the node groups scaled up first, which needs `--resume`.

### Account Removal

1. Remove the deployment as described under [Deployment Removal](#deployment-removal), including the stored certificate `tls-certificate` after its step 6. Resources and roles it created are not part of the stack.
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
    "secret_arn": "EXACT_INDEPENDENT_CERTIFICATE_STORE_ARN",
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
    "identity_provider": null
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
obtain its exact ARN from the reviewed store registration. For a genuine first
issuance, the separate `bootstrap_aws_certificate.py plan --create-store --first-use`
and its approved apply establish the empty store under the provisioning role.
For a retained certificate, set `certificate.source` to `retained` and record
`current_version`, `leaf_sha256` and the approved trust roots. Verify the retained
pair using the certificate verifier. A legacy serving target additionally needs
the independently recorded `legacy_cluster_uid` and `legacy_serving_secret_uid`.
Both must match the live target before registration, including on resume. An unregistered retained store
may need the `retained_authorization` evidence reference required by the
bootstrap helper. For first use, record a unique `first_use_job` name. After that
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
keyring entry to an object with its exact `arn` and `version`. The proof records
independent evidence of fresh empty identity custody or the verified recovered
keyring and data authority. The runtime observer validates the actual evidence
and current state. The setup command checks all references and hashes.

Before consumer activation add the descriptor's `activation_evidence` reference
(path and SHA-256). The record has `schema_version: 1`, the same four site fields,
`authorization: "activate-consumers"`, `candidate_sha256`,
`custody_evidence_sha256`, and two objects:

- `certificate` has the exact `arn`, `generation`, `version`, `leaf_sha256`,
  `cluster_uid` and `serving_secret_uid`.
- `data_authority` has `mode` (`fresh-empty` or `retained-restored`) and
  `proof` (path and SHA-256 of the independently reviewed evidence).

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

The command plans each stage, displays the site, account, hostname and custody mode, identifies its review record and displays the
exact approval hash. Enter that hash to approve the mutation. Each plan and
apply obtains a new provisioning-role session. A declined approval or missing
prerequisite stops the sequence. After resolving the prerequisite, use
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

Each plan writes `review.txt` and an approval hash. Review the complete plan
and cost assumptions. An apply requires the exact hash for that stage and
record. It checks the same descriptor, candidate, configuration revision,
S3 state object versions, applicable infrastructure outputs, cluster identity
and credential version history before mutation. Infrastructure plans preserve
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
changes are refused. The activation marker retains its indexed state and updates only its reviewed inputs. Replan after changed evidence or a failed or successful
apply.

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
| `refresh` | Plans and applies refresh-only to record the EKS API and endpoint addresses. |
| `credentials` | Keeps existing values and initializes only approved empty containers after independent certificate store registration and verified fresh or retained identity custody. |
| `external-credentials` | Uses [external credential sync](tools/sync_aws_external_credentials.py) to check the named sources and separately approve initialization of empty or verified staged credentials. Skip this stage if no external providers are configured. |
| `argocd` | Installs the Argo CD Helm release and establishes the reviewed initial revision in its immutable Terraform data resource. |
| `cluster-closed` | Creates or reconciles the root with certificate generation and candidate unset and serving readiness false. Only the closed infrastructure and suspended publisher may synchronize. |
| `candidate-staging` | Selects the reviewed immutable candidate for the closed root and verifies the candidate before the certificate steps. |
| `certificate-registration` | Plans and applies the independent bootstrap helper, registering an explicitly empty first-use target or seeding the verified retained pair. |
| `certificate-issuance` | Applies the exact registered generation and immutable candidate, with serving readiness false. |
| `certificate-first-use` | For fresh certificate issuance only, prepares the verified suspended publisher's explicit first-use Job and submits that exact manifest after approval. Its UID is recorded. Complete typed live Job and Pod inventories are re-read just before submission; a continuation token or existing publication attempt stops the action. |
| `certificate-ready` | For first use only, verifies the completed Job and publication image evidence, current version and fingerprint, then applies the independent ready registration transition. |
| `cluster` | Applies the same generation and immutable candidate with serving readiness true after the verified certificate, completed custody, data authority and reviewed activation. |
| `deployment` | Reads the current root revision and records the exact candidate patch for the reviewed deployment procedure. |
| `github` | Uses [GitHub environment setup](tools/configure_aws_github.py) to check role trust and existing protection, and separately approve reconciling the role secret and two site variables. |
| `github-initial-setup` | Optionally plans creation of a protected environment or addition of missing approved deployment refs, together with its role secret and site variables. |

For the private API setting, interactive setup asks for approval to open the
temporary Session Manager session before the cluster stages and closes it on
exit. For individual stages, after refreshing outputs, use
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
  "deployment_refs": [["branch", "main"], ["tag", "release-*"]]
}
```

With that field, use `plan github-initial-setup` followed by its own approved
`apply github-initial-setup`. The record contains the exact reviewers, refs,
role secret and site variables. The helper reuses matching protection, adds
only missing approved refs and refuses divergent existing policy. The ordinary
`github` stage accepts descriptors without this field and leaves protection
unchanged. The repository-wide deployment variable requires a separate
administrator action.

### TLS Registration and Runtime Fencing

Infrastructure and refresh both use the runtime branch's
`tools/verify_aws_runtime_plan.py --mode setup --operator plan|apply` interface
inside the already authenticated provisioning session, with the exact isolated
backend directory, generated variable file and saved plan. Its independent
receipt and the environment setup approval must both pass. A refresh-only plan
must keep the previously applied runtime lifecycle flags. Infrastructure plans
cannot make a lifecycle transition in ordinary setup.

The independently reviewed runtime observer at
`tools/check_aws_environment_runtime.py` accepts
`--descriptor FILE --stage STAGE --phase prepare|verify`, plus `--kubeconfig FILE`
for Argo CD and subsequent cluster stages. A pending certificate bootstrap resume
also requires the observer to accept `--resume-intent INTENT` during preparation
and independently verify the exact pending transition from live state. It is read-only. It checks actual
live state and returns a single JSON object with `schema_version: 2`, the exact
`account`, `environment`, `region`, `hostname`, `stage`, `phase`,
`candidate_sha256`, and an `evidence` object. The common evidence fields are:

| Field | Value |
| --- | --- |
| `states` | Exact S3 latest object identity for `aws` and `aws-cluster`, each null or `{version, etag}`. |
| `runtime_lifecycle` | Applied `runtime_enabled` and `runtime_access_fenced` booleans. Null only before initial infrastructure provisioning, with independent verification that no previously applied lifecycle exists. |
| `certificate` | The independent store `arn`, exact registration `tags`, complete `versions` map of version IDs to sorted stage labels, and `current` version or null. |

For `credentials`, all closed cluster/certificate stages, `cluster` and
`deployment`, also return `custody_evidence_sha256`. For `cluster` and
`deployment`, also return `activation_evidence_sha256`. Every Kubernetes stage
returns the live `cluster_uid` and `consumer_gate` (`closed` or `ready`),
and every Kubernetes stage after `argocd` returns `root_uid` (null only before
initial closed-root creation). The setup command compares these concrete
observations with independent state, live UIDs and reviewed evidence. Prepare
evidence is bound to the stage approval and rechecked immediately before apply.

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
| `cluster` | Verify ready TLS, exact confirmed registration, independent activation and data/authorization authority. Before apply the site is closed or already verified ready; after apply the consumer gate is ready. |
| `deployment` | Verify the ready runtime and exact immutable candidate evidence. The stage only records the deployment plan. |

The setup command invokes the actual certificate bootstrap, first-use manifest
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
the registration lock and verify the original authorization and exact pending
`BootstrapIntent`. Pass that intent using `--resume-intent INTENT` to both the new
`plan` and its approved `apply`, or to `run --from-stage certificate-registration`
or `run --from-stage certificate-ready` for a fresh interactive approval. The
pending intent and independently prepared bootstrap plan are bound to the approval.
Replacement registration remains blocked pending the separate publisher fencing procedure.

The generated credential writer has no standalone inventory-approval command.
Only the consumed environment approval and verified custody allow first keyring
initialization through the setup workflow. Every subsequent observation must match
the original reservation, first write and confirmation to the exact current ARN
and version. Independently reviewed retained custody uses its own exact pins.
Missing or unsuccessful runtime
integration stops any affected stage. Candidate promotion remains a separately
approved operation. Verify the live instance using
[Deployment Verification](#deployment-verification) after promotion.

## Provisioning

The configuration runs in an account prepared by the [account setup](#account-setup), which provides the provisioning role `trove-ENVIRONMENT-deployer`, the permission boundary `trove-ENVIRONMENT-boundary`, the public hosted zone and the state bucket `trove-ENVIRONMENT-tofu-state-ACCOUNT`.
Every role the configuration creates is named `trove-ENVIRONMENT-...` and carries that boundary.
All resources carry the tags `Project=Trove` and `Environment=ENVIRONMENT`.

Run the `infrastructure`, `refresh` and `credentials` stages under
[Operator Environment Setup](#operator-environment-setup) in that order. They
derive backend and variable inputs from the external descriptor, retain the
separate state keys, record the private endpoint addresses and initialize or
adopt generated credentials after the independent certificate store and custody
checks. Site variable files in the Terraform directories would compete with
the descriptor and are refused by setup.

A plan without changes lists `data.aws_lambda_function.deploy` as read during apply and ends with `Plan: 0 to add, 0 to change, 0 to destroy.`
The check block `deploy_function_not_blocked`, which reports a spend stop of the deploy function, reads the function again on every apply, so `tofu plan -detailed-exitcode` exits with 2 also when nothing changes.

The script generates the values listed under [Identity and Storage](#identity-and-storage), except `identity-provider-credentials` and `inference-provider-key`, and passes each to the AWS CLI on standard input, so no value appears in the OpenTofu state, files, command arguments or output.
A rerun keeps existing values. On an already initialized environment, the standalone secret writer can also fill empty non-keyring containers. A missing keyring requires the reviewed credential setup.
`--replace NAME` replaces one named secret; the consuming component must then pick up the new value, for example a database password through its database.
The source identity keyring and the inference keyring are never replaced, because retained data and platform credentials need them.

The node group runs two on-demand `t3.large` amd64 nodes.
IAM cannot restrict the instance types of a managed node group, so `eks.tf` fixes the instance type, capacity type and size, and the apply fails when EKS reports other values.
The dev environment deletes its secrets at once on destroy, so it can be rebuilt the same day; other environments keep deleted secrets recoverable for seven days.
`secret_recovery_window_days` overrides either default.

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
Switching between the settings changes the cluster in place and adds or removes the instance, its role, profile and security group.
The instance keeps no state; an apply after a new Amazon Linux image is published replaces it with one on that image.
In the production setting, the operator reaches the API through Session Manager, from `terraform/aws` with credentials of the provisioning role:

1. Install the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) for the AWS CLI. Its macOS package installer needs administrator rights; the signed `session-manager-plugin` binary from the macOS bundle also works from a directory on `PATH`.
2. Wait until the instance reports `Online`, about a minute after the apply:

   ```bash
   aws ssm describe-instance-information --region "$(tofu output -raw region)" \
     --filters "Key=InstanceIds,Values=$(tofu output -raw session_manager_instance_id)" \
     --query 'InstanceInformationList[].PingStatus' --output text
   ```

3. Run the `port_forward_command` output, which forwards local port 8443 to the API, and direct kubectl to it in another shell:

   ```bash
   endpoint=$(tofu output -raw cluster_endpoint)
   kubectl --server=https://127.0.0.1:8443 --tls-server-name="${endpoint#https://}" get nodes
   ```

4. Plan or apply the [cluster configuration](terraform/aws-cluster) through the forward with `-var kubernetes_api_url=https://127.0.0.1:8443`. It verifies the API's certificate for the cluster endpoint's name.
5. End the port forward with Ctrl-C in its shell. A plugin stopped in another way, for example as a background process, can leave the session open until it times out; list open sessions with `aws ssm describe-sessions --state Active` and end one with `aws ssm terminate-session --session-id SESSION_ID`.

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
- cert-manager with the role from `cert_manager_role_arn`, which may change only the TXT record `_acme-challenge.HOSTNAME` in the hosted zone `hosted_zone_id`, the DNS-01 issuer and the [platform certificate](infrastructure/aws/certificate.yaml), as described under [Identity and Storage](#identity-and-storage).
- External Secrets with the role from `secret_reader_identity`, as described under [Identity and Storage](#identity-and-storage).
- The Barman Cloud plugin of CloudNativePG, as described under [Backups](#backups).

## Cluster and Network

- Use a dedicated IPv4 EKS cluster with Linux EC2 nodes, Kubernetes 1.35 or later, and an ImageVolume-capable runtime.
  Kubernetes enables ImageVolume by default from 1.35, and the Amazon Linux 2023 EKS-optimized AMIs ship containerd 2.x, which supports it.
  Restrict pod access to EC2 instance metadata; the node launch template requires IMDSv2 with a hop limit of one. [CloudNativePG ImageVolume requirements](https://cloudnative-pg.io/docs/1.30/imagevolume_extensions/) and [EKS AMI releases](https://github.com/awslabs/amazon-eks-ami/releases).
- Use Amazon VPC CNI for pod networking and Calico in policy-only mode for Kubernetes NetworkPolicy enforcement.
  The Traefik and dashboard Services translate Service ports to different container ports, outside the native VPC CNI policy engine's supported configuration.
  Follow the Calico installation guidance for pod IP annotation and keep native VPC CNI policy enforcement disabled.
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
  Update the exact IP allowlists if endpoint addresses change. [S3 private DNS](https://docs.aws.amazon.com/AmazonS3/latest/userguide/privatelink-interface-endpoints.html), [STS VPC endpoints](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sts_vpc_endpoint_create.html), and [Secrets Manager VPC endpoints](https://docs.aws.amazon.com/secretsmanager/latest/userguide/vpc-endpoint-overview.html).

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
| `system:serviceaccount:external-secrets:external-secrets-sa` | `secretsmanager:GetSecretValue` on the exact AWS Secrets Manager secret ARNs for this deployment. `secretsmanager:GetSecretValue`, `secretsmanager:DescribeSecret`, `secretsmanager:PutSecretValue` and `secretsmanager:DeleteResourcePolicy` on `arn:aws:secretsmanager:REGION:ACCOUNT:secret:tls-certificate-??????`, to restore and save the platform certificate as described below. A customer-managed Secrets Manager key also requires `kms:Decrypt` on that key, and `kms:GenerateDataKey` for the save. |
| `system:serviceaccount:cert-manager:cert-manager` | `route53:ChangeResourceRecordSets` on the hosted zone, limited to the TXT record `_acme-challenge.HOSTNAME`, `route53:ListResourceRecordSets` on the hosted zone and `route53:GetChange`. |
| `system:serviceaccount:trove:trove-db` and `system:serviceaccount:trove:keycloak-db`, one role each | `s3:ListBucket` on the backup bucket, and `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/databases/CLUSTER*` of its own cluster. Barman Cloud checks the bucket with HeadBucket, which needs `s3:ListBucket` without a prefix condition, so each role can list the key names of the whole bucket. |
| `system:serviceaccount:trove:trove-artifact-cleanup` | `s3:GetBucketVersioning` on `arn:aws:s3:::BUCKET`, `s3:ListBucket` on it limited to the prefixes `study-export-archives/` and `derived/`, and `s3:DeleteObject` on `arn:aws:s3:::BUCKET/artifacts/*`, `arn:aws:s3:::BUCKET/study-export-archives/*` and `arn:aws:s3:::BUCKET/derived/*`. It cannot read or write objects. |
| `system:serviceaccount:trove:trove-artifact-backup` | `s3:ListBucket` on both buckets, `s3:GetObject` on `arn:aws:s3:::BUCKET/*`, `s3:PutObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/artifacts/*` and `arn:aws:s3:::BACKUP_BUCKET/keyring-versions/*`, and `secretsmanager:DescribeSecret` on the `source-identity-keyring` secret. |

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
Its bucket policy denies writing and deleting objects to every principal except the three backup roles above and the provisioning role, and denies requests without TLS.
The backup bucket is versioned and keeps noncurrent versions for seven days, as described under [Backups](#backups).
The S3 interface endpoint's policy admits requests only to the two buckets and reads of the ECR image layer bucket `prod-REGION-starport-layer-bucket`, from which nodes pull the EKS add-on images.
With private DNS, requests in the VPC to the regional S3 names of this region pass the endpoint, and a request to another bucket fails with `403 AccessDenied`, for example an agent update on the Session Manager instance.
Requests to other names, such as another region's, leave through the NAT gateway, so the limit holds for the pods whose NetworkPolicies admit only the endpoint addresses: the server, the artifact cleanup, the database pods and the artifact copy.
The server and cleanup roles have no access to it, and the database backup roles have none to the artifact bucket.
See [S3 permissions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_s3.html), [HeadBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadBucket.html), [S3 Versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html), and [Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html).

Set `S3_AUTH_MODE=aws-web-identity`, `S3_BUCKET`, and `S3_REGION` through the AWS application overlay.
The IRSA webhook supplies `AWS_ROLE_ARN` and the projected file identified by `AWS_WEB_IDENTITY_TOKEN_FILE`.
Leave `S3_ENDPOINT`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `AWS_ENDPOINT_URL`, `AWS_ENDPOINT_URL_STS` and `AWS_ENDPOINT_URL_S3` unset.

OpenTofu creates these Secrets Manager secrets without values, and [the secret script](tools/write_aws_secrets.py) writes all but `identity-provider-credentials`, `inference-provider-key` and `directory-credentials` before synchronization, as described under [Provisioning](#provisioning).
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

cert-manager issues the certificate for the hostname into the `trove-main-tls-secret` Secret, which Traefik, Keycloak, the server and the web pods mount, and renews it after two thirds of its lifetime, 30 days before a 90-day certificate expires.
It uses the Let's Encrypt production endpoint, because the server and the realm import verify the chain and hostname, which a staging certificate fails.
Let's Encrypt issues at most five certificates for the same hostname in seven days; see [Let's Encrypt rate limits](https://letsencrypt.org/docs/rate-limits/).
A deployment therefore keeps its certificate in Secrets Manager and reuses it when the cluster is built again, as described under [Stored Certificate](#stored-certificate).
See [Production Transport](README.md#production-transport) for the shared trust and renewal behavior.

A renewed certificate needs no restart.
Traefik serves it as soon as the Secret changes.
The kubelet updates the mounted certificate files within about a minute of that change, plus some jitter.
The server and web pods check their files once a minute, so they use the renewed certificate for new connections within about two minutes of the Secret update; Keycloak checks once an hour.
Traefik verifies the chain and hostname of these backends, so it also accepts a backend's earlier certificate until that one expires.

### Stored Certificate

External Secrets keeps the issued certificate and its key in the Secrets Manager secret `tls-certificate`, as one JSON value with the keys `tls.crt` and `tls.key`, defined in [`certificate.yaml`](infrastructure/aws/certificate.yaml):

- The independently approved TLS bootstrap creates or verifies the certificate store and its ownership metadata. The generated credential writer requires an existing store and leaves TLS material and registration to that bootstrap.
- The PushSecret `trove-main-tls-save` saves the certificate in the last sync wave, together with Keycloak and the databases and once the Certificate is ready, and then checks every ten minutes, so a renewal is saved within ten minutes. An unchanged certificate writes no new version.
- On a new cluster, the ExternalSecret `trove-main-tls-restore` writes the stored certificate into `trove-main-tls-secret` one sync wave before the Certificate. It adds the annotations that name the Certificate and its issuer, so cert-manager accepts the certificate and requests no new one. It writes the Secret once and never again, so it does not overwrite a renewal.
- cert-manager requests a new certificate when the restored one is expired, due for renewal or for another hostname. The save then stores the new one.
- Without a stored certificate, on the first deployment of an environment, the restore creates the Secret with empty values, and cert-manager issues into it.

OpenTofu does not manage the secret, so it holds no value in the OpenTofu state, and [Deployment Removal](#deployment-removal) keeps it for the next deployment of the environment.
The restore runs only when the ExternalSecret is created; on a running deployment it replaces the Secret with the stored value, and without a stored value it empties the Secret, so cert-manager issues a new certificate.
External Secrets and Argo CD report only names and conditions, never the certificate or key.
A stored value that is not JSON stops the restore with an error, and the `infrastructure` Application then does not progress past it; delete the secret as under [Deployment Removal](#deployment-removal) to issue a new certificate.

Check the stored certificate's dates and names without printing the key:

```bash
aws secretsmanager get-secret-value --region "$(tofu output -raw region)" --secret-id tls-certificate \
  --query SecretString --output text | jq -r '."tls.crt"' | openssl x509 -noout -subject -ext subjectAltName -dates
```

### Certificate Issuer

The site value `staging_certificate` of the [cluster configuration](terraform/aws-cluster) issues the certificate from the Let's Encrypt staging endpoint instead, through the [staging certificate component](infrastructure/components/staging-certificate).
It is off by default.
Use it for test rebuilds and quick iterations of the account, network and cluster setup that should not use a production certificate; the staging endpoint has its own, higher limits.
Browsers and the platform's own clients do not trust staging certificates: the realm import and the server cannot verify Keycloak through the load balancer, so the realm import fails and sign-in does not work.
With the staging issuer selected, the deployment neither restores nor saves the certificate, so the production certificate in `tls-certificate` stays unchanged.
A rebuild with the setting back at `false` restores the stored production certificate.
Setting it back to `false` on a running deployment requests a new production certificate, because the staging certificate's request is still current; the save then stores the new one.

### Forced Renewal

A forced renewal counts toward the rate limit.
First count the certificates issued for exactly the hostname in the last seven days, for example on [crt.sh](https://crt.sh) or with the [Cert Spotter API](https://sslmate.com/help/reference/ct_search_api_v1) at `https://api.certspotter.com/v1/issuances?domain=HOSTNAME`.
`cmctl renew -n trove trove-main-tls-cert` starts a renewal; without `cmctl`, add the `Issuing` condition that it sets:

```bash
kubectl patch certificate -n trove trove-main-tls-cert --subresource=status --type=json -p "[{\"op\": \"add\",
  \"path\": \"/status/conditions/-\", \"value\": {\"type\": \"Issuing\", \"status\": \"True\",
  \"reason\": \"ManuallyTriggered\", \"message\": \"Certificate re-issuance manually triggered\",
  \"lastTransitionTime\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}]"
kubectl get certificate -n trove trove-main-tls-cert -o jsonpath='{.status.revision} {.status.notBefore}{"\n"}'
```

The renewal is complete when the revision has increased and the Certificate is Ready again.
While an earlier authorization of the ACME account for the hostname is still valid, Let's Encrypt reuses it, and the renewal runs no DNS-01 challenge; `kubectl get challenges -n trove` then stays empty.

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

1. Apply `terraform/aws` for the cleanup role and the `server-cleanup-db-credentials` secret, and run the secret script, which writes only the new secret and keeps the others. The operator Job needs this secret; without it the Job fails and the `apps` Application does not update the server.
2. Apply `terraform/aws-cluster`, which passes the cleanup role to the CronJob's service account. Its patch matches nothing at a commit without the CronJob, so the deployed commit keeps synchronizing, and the first runs of the job already have the role.
3. Deploy the commit with the [Development Database Reset](#development-database-reset). The commit that added the CronJob also changed the export cleanup schema in place: `migrate --yes` leaves an existing schema unchanged, and the operator Job's grants then fail on the missing cleanup function. The Deploy workflow stops at its schema check for the same reason. The reset runs only in the `dev` environment; any other deployment of this change starts from a new database.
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

The [infrastructure overlay](infrastructure/aws/backup.yaml) backs up both database clusters and the artifacts to the backup bucket from the `backup_bucket` output.

The pinned CloudNativePG 1.30.1 (chart 0.29.1) still accepts the built-in `barmanObjectStore` backup, which is deprecated since 1.26 and which the CloudNativePG documentation announces for removal in 1.32.0.
It runs the Barman Cloud tools of the PostgreSQL image, and the pinned minimal PostgreSQL images do not contain them.
The clusters therefore use the [Barman Cloud plugin](https://cloudnative-pg.io/plugin-barman-cloud/), installed by the [`barman-cloud-plugin` Application](argocd-apps/aws/barman-cloud-plugin.yaml) from chart 0.9.0 (plugin 0.16.0) next to the operator in `cnpg-system`.
The plugin requires CloudNativePG 1.30 or later and cert-manager, which issues the certificates between the operator and the plugin.
It adds a sidecar with the Barman Cloud tools to each database pod; the `infrastructure` Application waits for it in a later sync wave.

| What | Schedule | Where in the backup bucket | Retention |
| --- | --- | --- | --- |
| WAL of `trove-db` and `keycloak-db` | Continuously, at least every five minutes while the database writes | `databases/SERVER/wals/` | 14 days |
| Base backups of both clusters | Daily at 03:00 (`trove-db`) and 03:15 UTC (`keycloak-db`), and once when the cluster is created | `databases/SERVER/base/` | 14 days: the plugin keeps the base backups and WAL needed to recover to any point in the last 14 days |
| Artifacts | Daily at 04:00 UTC | `artifacts/` | Until the backup bucket is emptied |
| Version IDs and staging labels of the source identity keyring | Daily at 04:00 UTC, before the copy | `keyring-versions/TIME.json` | Until the backup bucket is emptied |

`SERVER` is the cluster name, or the name set under [Replacing a Cluster](#replacing-a-cluster).
Each cluster's service account carries its own role, which can use only the prefixes that start with its cluster name and has no access to the artifact bucket.
The CronJob `trove-artifact-backup` runs `aws s3 sync` with a role that only reads the artifact bucket and adds objects under `artifacts/` and `keyring-versions/`.
It copies the objects that are missing in the backup bucket and deletes nothing, so artifacts that the server deletes stay in the backup bucket, and a restore of `artifacts/` brings them back.
A restore therefore also puts the deleted artifacts and export attempts back into the cleanup queue, as described under [Replacing a Cluster](#replacing-a-cluster).
S3 replication and AWS Backup need versioning on the artifact bucket, which the server refuses, so the copy is a job.
The backup bucket itself is versioned: an object that a backup role overwrites or deletes stays as a noncurrent version for seven days, and only the provisioning role may delete versions; the lifecycle rule removes them after the seven days.
The NetworkPolicy `allow-backup-to-aws-storage` lets the database pods and the job reach the S3 and STS interface endpoints, and `allow-artifact-backup-to-secrets-manager` lets the job reach the Secrets Manager endpoint.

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

A cluster whose WAL archiving fails reports it in its `ContinuousArchiving` condition, and its WAL then accumulates on its volume until the volume is full.
Check both clusters after every change to them:

```bash
kubectl get cluster -n trove trove-db keycloak-db \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}{end}'
```

### Source Identity Keyring

A restore needs the version of the `source-identity-keyring` secret that holds the keys of the restored data.
The keyring is not append-only: it holds one to eight keys, and `rewrap` seals an envelope again under the current key, after which an older key can be removed ([`SourceIdentityKeyring.swift`](../TroveServer/Sources/TroveServer/Modules/Source/SourceIdentityKeyring.swift), `init` and `rewrap`).
The artifact copy job therefore records, daily before it copies, the secret's version IDs and their staging labels, never its value, from `secretsmanager:DescribeSecret` on that one secret.
For a restore to a point in time, use the version marked `AWSCURRENT` in the first record after that time, and read it with `aws secretsmanager get-secret-value --secret-id source-identity-keyring --version-id VERSION_ID`.
Secrets Manager can remove a version without a staging label; after replacing the keyring, keep the earlier version's `AWSPREVIOUS` label, or add a label with `aws secretsmanager update-secret-version-stage`, for as long as backups need it.

The keyring is not copied to the backup bucket.
In the dev environment, `tofu destroy` deletes the secret at once without a recovery window, while a backup bucket that holds objects remains, so those backups cannot be decrypted afterwards.
Other environments keep deleted secrets recoverable for seven days; production also needs an escrow copy of the keyring outside this deployment, which `tofu destroy` does not reach.

### Restore Check

A restore check starts fresh clusters from the backups, here `trove-db-restore` and `keycloak-db-restore` next to the running clusters.
Each copies the specification of its source cluster, recovers from the source's base backup and WAL, and archives nothing itself.
It uses the source cluster's service account, so it reads the backups with the source's role:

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
Remove the clusters after the check, then their volumes as under [Deployment Removal](#deployment-removal):

```bash
kubectl delete cluster -n trove trove-db-restore keycloak-db-restore
```

### Replacing a Cluster

When `trove-db` or `keycloak-db` loses its data, Argo CD creates the cluster again with `initdb`.
The new cluster's archiver then finds the earlier archive under the same server name, refuses to archive into a non-empty archive, and the cluster runs without backups while its WAL fills the volume.
Replace a lost cluster from its backups instead, through the infrastructure overlay:

1. Append a patch for the cluster as the last entry of `patches` in [`infrastructure/aws/kustomization.yaml`](infrastructure/aws/kustomization.yaml): `bootstrap` with `initdb: null` and `recovery: {source: origin}`, an `externalClusters` entry `origin` that reads the earlier archive, and a new `serverName` for the cluster's own archive. Placed before the patch that adds the plugin to both clusters, the new `serverName` is replaced without an error, and the recovered cluster archives into the earlier, non-empty archive. For `trove-db`:

   ```yaml
   - patch: |
       apiVersion: postgresql.cnpg.io/v1
       kind: Cluster
       metadata:
         name: trove-db
         namespace: trove
       spec:
         bootstrap:
           initdb: null
           recovery:
             source: origin
         externalClusters:
           - name: origin
             plugin:
               name: barman-cloud.cloudnative-pg.io
               parameters:
                 barmanObjectName: trove-backup
                 serverName: trove-db
         plugins:
           - name: barman-cloud.cloudnative-pg.io
             isWALArchiver: true
             parameters:
               barmanObjectName: trove-backup
               serverName: trove-db-2
   ```

   The earlier `serverName` is the cluster name, or the name of the previous replacement. The new one is the cluster name followed by `-` and the next number, such as `trove-db-2` and then `trove-db-3`, because the cluster's role may write only below `databases/CLUSTER*` and the [development database reset](#development-database-reset) deletes exactly these names.
2. Deploy the commit as described under [Revision and Image Digests](#revision-and-image-digests), with `--revision` and the digests and validator identity that run.
3. Delete the cluster, and with it its volume claims; Argo CD creates it again from the recovery bootstrap:

   ```bash
   kubectl delete cluster -n trove trove-db
   kubectl wait -n trove --for=condition=Ready cluster/trove-db --timeout=30m
   ```

4. Check the server name it archives under and its `ContinuousArchiving` condition, and delete the retained volume of the lost cluster as under [Deployment Removal](#deployment-removal):

   ```bash
   kubectl get cluster -n trove trove-db -o jsonpath='{.spec.plugins[0].parameters.serverName}{"\n"}'
   ```


Keep the patch: the overlay describes the cluster as it now runs.
Restore the artifacts with the provisioning role from `TroveInfrastructure/aws/account` if the artifact bucket lost objects:

```bash
./aws-operator.sh aws s3 sync "s3://BACKUP_BUCKET/artifacts" "s3://ARTIFACT_BUCKET" --copy-props metadata-directive
```

The copy also brings back objects that the cleanup deleted, whose rows have left the cleanup queue.
Put those rows back into the queue from the primary database pod, so the next cleanup run deletes the objects once more and retires the rows again:

```bash
kubectl exec -n trove "$(kubectl get pod -n trove -l cnpg.io/cluster=trove-db,cnpg.io/instanceRole=primary -o name)" \
  -c postgres -- psql -U postgres -d trove -v ON_ERROR_STOP=1 -c "
  UPDATE stored_artifacts SET cleanup_after = now() WHERE state = 'discarding' AND cleanup_after IS NULL;
  UPDATE study_export_attempts SET cleanup_after = now() WHERE cleanup_after IS NULL AND last_deleted_at IS NOT NULL;"
```

## Argo CD and Site Values

The [cluster configuration](terraform/aws-cluster) installs Argo CD with the chart version pinned in [the bootstrap script](tools/setup.py), the [shared](bootstrap/helm-values/base.yaml) and [AWS](bootstrap/helm-values/aws.yaml) values, the [`trove` project](argocd-apps/aws/project.yaml) and the [`root-aws` Application](argocd-apps/aws/root-app.yaml) with automated sync.
The project admits this repository and the pinned chart repositories as sources, the platform's namespaces as destinations and the cluster-scoped kinds the charts and overlays install; the root and every child Application belong to it.
The root also empties the `default` project, which Argo CD creates with every source and destination allowed, so an Application outside the `trove` project cannot synchronize.
The projects guard against mistakes; they do not confine the manifests of the deployed commit, which can change Argo CD's own configuration in the `argocd` namespace, and the publication approval of a candidate controls what is deployed.
An Application is healthy only after its children are synchronized and healthy, so the root becomes healthy only once secrets, certificate and images exist.
The AWS health check for the CloudNativePG `Database` waits for the database extension before the schema Job runs.

The committed AWS overlays hold placeholders for every account-specific value.
The cluster configuration reads the values from the outputs of the infrastructure configuration's state and writes them into the root's `spec.source.kustomize.patches`, rendered from [`site-patches.yaml.tftpl`](terraform/aws-cluster/site-patches.yaml.tftpl): hostname, region, hosted zone, VPC, cluster name, role ARNs, buckets, subnets and Elastic IP allocations, the NetworkPolicy addresses and the overlay paths.
The variable `overlay` selects `aws-dev`, the development sizing, or `aws`.
The variable `identity_provider` adds sign-in through an identity provider, as described under [Identity Provider](#identity-provider), the variable `team_invitation_domains` lists the email domains of [team invitations](#team-invitations), and the variable `inference_provider` adds the deployment's [inference provider](#inference-provider).
The variable `staging_certificate` selects the Let's Encrypt staging issuer for test rebuilds, as described under [Certificate Issuer](#certificate-issuer).

From `TroveInfrastructure/terraform/aws-cluster`, with credentials of the provisioning role, after the [provisioning](#provisioning) steps:

Use the `argocd` stage under [Operator Environment Setup](#operator-environment-setup)
to establish the Helm release and persisted initial revision, then use
`cluster-closed`, `candidate-staging`, certificate registration and private
issuance stages. The `cluster` stage opens the verified consumer gate only
after the independent serving and data authority checks. The setup descriptor
supplies the cluster backend and site variables and the isolated Kubernetes
configuration.

After the first apply, the children stay at the placeholder revision `DEPLOYMENT_REVISION` and do not synchronize until the operator command under [Revision and Image Digests](#revision-and-image-digests) has run; this state is expected and is no failure.

`make validate` renders the overlays locally, and `python3 tools/render_charts.py argocd-apps/aws DIRECTORY` renders their charts the way Argo CD does.
The [deployment tests](tools/tests/test_deployment.py) render the root with test site values and annotations and then each child, and fail on any remaining placeholder.

Apply again after the infrastructure outputs change, for example when EKS replaces its private API interfaces during a version update or a spend limit stage has released the load balancer addresses: run `tofu apply -refresh-only` in `terraform/aws` and then plan and apply here.
The apply changes only the site values.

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

Write the client secret to `identity-provider-credentials` before applying `identity_provider`, without placing it in a file or command argument, for example from the macOS Keychain. Without a value, the ExternalSecret `keycloak-identity-provider-secret` in sync wave -1 does not become healthy and holds the synchronization of the `infrastructure` Application.

```bash
security find-generic-password -w -s KEYCHAIN_ITEM \
  | python3 -c 'import json, sys; print(json.dumps({"clientSecret": sys.stdin.read().strip()}))' \
  | aws secretsmanager put-secret-value --region REGION --secret-id identity-provider-credentials --secret-string file:///dev/stdin
```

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

Write the provider's key once, before the first synchronization with the provider, from `TroveInfrastructure/terraform/aws` with credentials of the provisioning role.
The script reads it from standard input, here from the macOS Keychain, and passes it to the AWS CLI on standard input:

```bash
security find-generic-password -s inference-provider-key -w |
  python3 ../../tools/write_aws_secrets.py --region "$(tofu output -raw region)" --inference-provider-key
```

The operator Job runs `provision-inference` after schema initialization and before the grants, with the schema owner's login and the operator role, as the [server](../TroveServer/README.md#inference-provider) describes.
It creates the initial teams, sets the allowance, registers the route, imports the key from `inference-provider-key` into a platform credential once, assigns it to the initial teams, selects the route as the platform default when none was selected and grants the default to the initial teams.
Only that container receives the role's credentials; the annotation `eks.amazonaws.com/skip-containers` keeps them from the schema and grant containers.
The key never enters the OpenTofu state, a Kubernetes Secret, a command argument or a log; the vault holds it sealed with the inference keyring.
Rotate or revoke the credential as a platform administrator; a new value in `inference-provider-key` changes nothing, because later generations carry the active key over.
A team creates its connection and approves its policy as for any route.

Changing a value of `inference_provider` or the list of initial teams changes the route, so raise `generation` by one in the same apply; the operator Job stops on a changed route without its next generation.
The next generation gets its own platform credential with the key of the previous generation's active credential, and a platform default that the Job selected follows it.
The latest decision of an administrator stays: after an administrator revoked the credential that held the key, the next generation gets none and an administrator registers one, and a team whose latest assignment or default grant is revoked does not get it back, while one that an administrator restored keeps it.
A credential that never held a key, such as an unconfirmed one that was revoked, does not count as a revoked key.
A write that the secret store refuses fails the Job, so the sync runs it again.
Only teams that the server created from `initial_teams` have the identifiers that the route binds; the Job names a listed team that existed under its name before in a warning, and such a team is not reached.
When the Job reports an unconfirmed credential, revoke it as a platform administrator and register one with the provider's key.

The server sends requests to the provider's endpoint and reaches the platform credentials through the Secrets Manager endpoint.
A NetworkPolicy selects addresses, not host names, so by default the server may connect to every public address on the port of `base_url`, 443 unless the URL names another.
When the provider's addresses are known, `egress_cidrs`, such as `["192.0.2.0/24"]`, admits only those ranges on that port, also private ones; the server connects only to the endpoint of a registered route either way.
The operator Job reaches the STS and Secrets Manager endpoints; its NetworkPolicy admits the addresses of the S3 and STS endpoints, which the site values list together, and those of the Secrets Manager endpoint.
Platform credentials are secrets that the server and the operator create outside the OpenTofu state, one per credential; the removal script under [Deployment Removal](#deployment-removal) deletes them.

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

Write the password to `directory-credentials` before applying `directory`, without placing it in a file or command argument, for example from the macOS Keychain. Without a value, the ExternalSecret `trove-directory-credentials` in sync wave -1 does not become healthy and holds the synchronization of the `infrastructure` Application.

```bash
security find-generic-password -w -s KEYCHAIN_ITEM \
  | python3 -c 'import json, sys; print(json.dumps({"password": sys.stdin.read().rstrip("\n")}))' \
  | aws secretsmanager put-secret-value --region REGION --secret-id directory-credentials --secret-string file:///dev/stdin
```

The server reads the password from `/run/secrets/directory/password` at start, so a changed password applies after the server pods restart. It does not appear in the repository, the rendered manifests, the site values or the OpenTofu state.

## Revision and Image Digests

The root's `spec.source.targetRevision` and six annotations in its `spec.source.kustomize.commonAnnotations` select what runs: `troveplatform.org/revision` with the commit, `troveplatform.org/server-digest`, `troveplatform.org/web-digest`, `troveplatform.org/fhir-validator-digest` and `troveplatform.org/document-extractor-digest` with the image digests, and `troveplatform.org/fhir-validator-identity` with the validator identity that the server expects.
Committed replacements in the [AWS Argo CD overlay](argocd-apps/aws/kustomization.yaml) copy them into every child that reads this repository, the Traefik values source, and the image digests and the pod annotation with the validator identity of the `apps` Application; chart versions stay as committed.

A deployment writes only these fields and OpenTofu never writes them.
The cluster configuration sets the revision only when it creates the root and treats both fields as computed afterwards, so a plan reads them from the cluster and reports no change after a deployment.
An apply sends their current values back unchanged; if a deployment changes them between plan and apply, the apply fails with a field conflict and is planned again.

The first deployment of an instance and a return to an earlier commit are operator steps with the provisioning role.
From `TroveInfrastructure/aws/account`, with the kubeconfig from the `credentials_command` output and the `candidate.json` from the `Trove-Published-Candidate` artifact of a published candidate:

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
It runs only while the repository variable `TROVE_DEPLOYMENT_ENABLED` is `true`, so candidates can be published without being deployed.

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

1. Read `candidate.json` from the `Trove-Published-Candidate` artifact that the run's publication job uploaded, by its artifact ID, and require its commit to be the run's commit.
2. Request the revision endpoint `https://HOSTNAME/api/v0/revision`, which answers without authentication with `{"revision": "COMMIT"}`. If it does not answer within about a minute, stop and use the operator command under [Revision and Image Digests](#revision-and-image-digests); this is also how the first commit of an instance is deployed.
3. If the instance serves the commit, skip to the smoke check. If the commit is an ancestor of the deployed commit, a push run ends without deploying, because a later push deployed first, and a manual run stops; returning to an earlier commit is the operator command. Stop if `TroveServer/Sources/TroveServer/Migrations` or `TroveInfrastructure/database-operator` differ between the deployed commit and the commit, as described under [Development Database Reset](#development-database-reset).
4. Check that the deployment environment supplies a valid role ARN, assume the GitHub deployment role through OpenID Connect and invoke the function once.
5. Poll the revision endpoint for up to 30 minutes until the instance serves the commit. The Argo CD values end a sync after six hours.
6. Smoke check: the revision endpoint, the dashboard at `https://HOSTNAME/` and the OpenID configuration of the realms `trove` and `trove-researchers` at `https://HOSTNAME/auth/realms/REALM/.well-known/openid-configuration` each answer 200 over TLS with a certificate valid for the hostname.

One deployment runs at a time per environment, and a running deployment is never cancelled: Build and Test runs each push in its own concurrency group without cancellation, and scheduled and manual runs in groups of their own, so a later push to `main` does not cancel the earlier commit's deployment; its own deployment waits for the running one.
GitHub keeps one pending deployment per environment, so a newer run replaces a pending one.
GitHub's deployment history of the environment lists each deployment.

A repository administrator creates the GitHub environment `dev` with a deployment branch policy that admits only `main` and no required reviewers, and gives it:

| Setting | Value |
| --- | --- |
| Secret `AWS_DEPLOY_ROLE_ARN` | ARN of the role `trove-dev-github-deploy` |
| Variable `AWS_REGION` | Region of the account setup |
| Variable `TROVE_HOSTNAME` | The `hostname` output of the infrastructure configuration |

The administrator then sets the repository variable `TROVE_DEPLOYMENT_ENABLED` to `true`, after the operator has deployed the first commit.

The environment decides who may deploy: only jobs in it receive the role, and its branch policy admits only runs on `main`.
A manual candidate run on `main` with `revision` set to a feature-branch commit deploys that commit.
A deployment applies the commit's manifests, including Applications, RBAC and NetworkPolicies, with Argo CD's cluster permissions.
The approval of the `image-publication` environment before a candidate is published therefore also approves what its deployment applies.
The next deployment from `main` replaces a feature-branch commit.

## Development Database Reset

Development schemas target fresh databases, so a commit whose schema sources differ from the deployed commit stops the Deploy workflow.
[`reset_aws_database.py`](tools/reset_aws_database.py) recreates the Trove database at the new commit and deletes its data.
It refuses every environment other than `dev`, a role other than `trove-dev-deployer` and a kubeconfig for another cluster.
Run it from `TroveInfrastructure/aws/account` with the `candidate.json` of the new commit and the `artifact_bucket` and `backup_bucket` outputs of the infrastructure configuration.
The prefixes it deletes follow from these names alone, and it fails when the deployed manifests name other buckets or lack the `trove-backup` ObjectStore or the `trove-artifact-backup` CronJob, so a deployed commit cannot direct it elsewhere.
In an environment without backups, `--no-backups` replaces `--backup-bucket`, and nothing in a backup bucket is deleted.
Before it changes anything, it also checks that the EBS CSI driver's tags of each volume name the volume's claim.
First list what it would delete, then run it with `--yes`:

```bash
reset=(./kubectl-operator.sh "$KUBECONFIG" python3 ../../tools/reset_aws_database.py
  --environment dev --candidate candidate.json
  --artifact-bucket "$(./tofu-operator.sh ../../terraform/aws output -raw artifact_bucket)"
  --backup-bucket "$(./tofu-operator.sh ../../terraform/aws output -raw backup_bucket)")
"${reset[@]}"         # lists the Cluster, claims, volumes and S3 prefixes
"${reset[@]}" --yes   # deletes them and deploys the new commit
```

It runs these steps in order:

1. Turn off automated sync on `root-aws`, then on `infrastructure` and `apps`, and end their running operations. The root goes first, because its sync restores the children's sync policy, and the self-heal of `infrastructure` would recreate the database at the old commit.
2. Delete the `trove-db` Cluster and its volume claims, then for each retained volume first its EBS volume and then the PersistentVolume, so a rerun after an interruption still finds what is left.
3. Delete the base backups and WAL of `trove-db` under `databases/trove-db/` and every `databases/trove-db-NUMBER/` prefix in the backup bucket: the cluster's server name and the names of earlier archives that a replacement under [Replacing a Cluster](#replacing-a-cluster) left, such as `databases/trove-db-2/`. Without them, the new cluster could not archive to a destination that already holds WAL of the same server name.
   The backup bucket is versioned, so the deleted objects stay as noncurrent versions until its lifecycle rule expires them after seven days; archiving lists only current objects.
4. Delete every object in the artifact bucket, then the artifact copy under `artifacts/` in the backup bucket.
5. Set the new commit, digests and validator identity with `set_aws_revision.py` and turn automated sync on for `root-aws` again. Its sync restores the children's sync policy, and Argo CD creates the database and runs the schema Job.

The Keycloak database, its backups under `databases/keycloak-db/` and the keyring records under `keyring-versions/` are kept.
Run the Deploy workflow again afterwards; it finds the new commit deployed and runs the smoke check.

## Development Sizing

The `aws-dev` overlays, [`apps/aws-dev`](apps/aws-dev/kustomization.yaml) and [`infrastructure/aws-dev`](infrastructure/aws-dev/kustomization.yaml), change sizing: one server and one web replica without disruption budgets, 10 GiB database volumes, and requests of 100m CPU and 256 MiB for the server and each database, 250m CPU and 768 MiB for Keycloak and 100m CPU and 2 GiB for the FHIR validator.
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
Run them from `TroveInfrastructure/aws/account` with the kubeconfig from the `credentials_command` output and the operator scripts, here as shell functions:

```bash
kubectl() { ./kubectl-operator.sh "$KUBECONFIG" kubectl "$@"; }
aws() { ./aws-operator.sh aws "$@"; }
output() { ./tofu-operator.sh ../../terraform/aws output "$@"; }
```

In the production API setting, the `kubectl` function also needs `--server=https://127.0.0.1:8443 --tls-server-name=ENDPOINT_HOST` for the port forward, as described under [Kubernetes API Access](#kubernetes-api-access).

Record the results as described under [Evidence Record](#evidence-record).
Before study data is used, data checks complete the verification: a synthetic artifact uploaded, downloaded and deleted across a refresh of the server's web identity credentials, a synthetic event validated, and a restore of the databases, the artifacts and the matching keyring as under [Restore Check](#restore-check).
Use an AWS account that is approved for the data it will hold.
High availability and egress for additional integrations require site configuration.

If an Application's health looks stale, for example Progressing while every resource it names is ready, refresh it with `kubectl annotate application -n argocd NAME argocd.argoproj.io/refresh=normal`.

### Argo CD

Every Application is `Synced` and `Healthy`.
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
`EKS_CONTEXT` is the context that the `credentials_command` output writes, `trove-ENVIRONMENT`.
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

The deployment has eleven Secrets Manager secrets from OpenTofu: the eight that the secret script writes, `identity-provider-credentials`, `inference-provider-key` and `directory-credentials`, and one more for each platform inference credential.
The operator provisions `tls-certificate` independently for the [stored certificate](#stored-certificate), outside the state.
Eight ExternalSecrets map seven of the generated secrets, because `keycloak-db-credentials` feeds both `keycloak-db-secret` and `keycloak-postgres-credentials`, and a ninth, `trove-main-tls-restore`, maps `tls-certificate`.
With an identity provider, `keycloak-identity-provider-secret` maps `identity-provider-credentials`, with an inference provider, `trove-inference-keyring` maps `inference-keyring`, and with a directory, `trove-directory-credentials` maps `directory-credentials`.
The store is valid and ready, and every ExternalSecret reports `SecretSynced`:

```bash
kubectl get clustersecretstore secret-store
kubectl get externalsecrets -A
kubectl get pushsecret -n trove trove-main-tls-save
```

The PushSecret is ready, and a Certificate that was restored has no CertificateRequest: `kubectl get certificaterequests -n trove` lists none named `trove-main-tls-cert-*`.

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
  keycloak.trove.svc:8443 trove-server-service.trove.svc:8080 "${balancers[@]}" "${endpoints[@]}" example.com:443)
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
| Load balancer addresses, port 443 | not restricted | blocked | connected |
| Storage endpoint addresses, port 443 | not restricted | blocked | connected |
| `example.com`, port 443 | not restricted | blocked | blocked |

`default` has no NetworkPolicies, so they do not restrict the egress of the `outside` pod.
The name lookup from `unlisted` succeeds: every pod in `trove` except the validator may query DNS.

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

To verify a renewal, run the check before and after a [forced renewal](#forced-renewal).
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

Each verification of an environment is recorded in `TroveInfrastructure/evidence/aws-ENVIRONMENT.md`, which a later verification updates; Git keeps the earlier versions.
The record names roles and resources by purpose, such as the server role or the backup bucket, and contains no account numbers, ARNs, IP addresses or resource IDs.
Command logs, plans and outputs contain them, so they stay outside the repository.
It distinguishes verified behavior, attestations, plans and unknowns, and it has these sections:

| Section | Content |
| --- | --- |
| Release and Configuration | Commit, candidate run and attempt, the four image references with digests, validator identity, overlays and identity provider, Kubernetes version and nodes, region, date of the verification, operator by role, and review date. |
| Stores and Retention | Each database, bucket and secret store with its configuration and retention. |
| Runtime Roles | Each role by purpose, the service account that uses it, and what showed that it works. |
| Provider Routes | Each route to the load balancer, the interface endpoints and the Kubernetes API, and what verified it. |
| Verified Behavior | Each check of this section with its result. |
| Limits and Unknowns | Checks not done and why, and observed limits. |

## Cost Estimate

Estimated cost of the development sizing in `us-west-2`, from the on-demand list prices on the AWS pricing pages for [EKS](https://aws.amazon.com/eks/pricing/), [EC2](https://aws.amazon.com/ec2/pricing/on-demand/), [EBS](https://aws.amazon.com/ebs/pricing/), [VPC, NAT gateway and public IPv4 addresses](https://aws.amazon.com/vpc/pricing/), [PrivateLink](https://aws.amazon.com/privatelink/pricing/), [Elastic Load Balancing](https://aws.amazon.com/elasticloadbalancing/pricing/), [Secrets Manager](https://aws.amazon.com/secrets-manager/pricing/), [CloudWatch](https://aws.amazon.com/cloudwatch/pricing/) and [Route 53](https://aws.amazon.com/route53/pricing/).
Usage charges, such as data processed by the NAT gateway and endpoints, data transfer, artifact storage and requests, and Route 53 queries, are small for a development deployment and not included.
Confirm the prices on those pages before relying on the figures.

| Service | Resources | Assumed price | Per day (USD) | Per month (USD) |
| --- | --- | --- | ---: | ---: |
| EKS | One cluster, standard support | 0.10 per hour | 2.40 | 73.00 |
| EC2 | Two `t3.large` on-demand nodes | 0.0832 per hour each | 3.99 | 121.47 |
| EBS | Two 20 GiB node volumes and two 10 GiB database volumes, gp3 | 0.08 per GiB-month | 0.16 | 4.80 |
| NAT gateway | One gateway | 0.045 per hour | 1.08 | 32.85 |
| Interface endpoints | S3, STS and Secrets Manager in two zones | 0.01 per hour per zone | 1.44 | 43.80 |
| Network Load Balancer | One load balancer, at most one capacity unit | 0.0225 per hour and 0.006 per capacity unit hour | 0.68 | 20.81 |
| Public IPv4 addresses | NAT gateway and two load balancer addresses | 0.005 per hour each | 0.36 | 10.95 |
| Secrets Manager | Twelve secrets and one per platform inference credential, assuming thirteen | 0.40 per secret-month | 0.17 | 5.20 |
| S3 backups | Base backups and WAL of both databases for 14 days and noncurrent versions for seven more, assuming 4.5 GB, and about 18,000 PUT requests for WAL segments every five minutes | 0.023 per GB-month and 0.005 per 1,000 PUT requests | 0.01 | 0.19 |
| Total | | | 10.29 | 313.07 |

A month has 730 hours.
The account setup bills the hosted zone at 0.50 USD per month and the state bucket's storage, a few cents per month.

The production API setting adds:

| Service | Resources | Assumed price | Per day (USD) | Per month (USD) |
| --- | --- | --- | ---: | ---: |
| EC2 and EBS | One `t3.micro` with standard credits and an 8 GiB gp3 volume | 0.0104 per hour and 0.08 per GiB-month | 0.27 | 8.23 |
| CloudWatch Logs | Audit and authenticator logs, assuming 0.5 GB per day | 0.50 per GB ingested, storage for seven days | 0.25 | 7.70 |

The log volume depends on the API traffic; check the log group's ingestion in the first days.

## Deployment Removal

`tofu destroy` removes every resource in the OpenTofu state and leaves the account setup, the hosted zone and the state bucket.
Kubernetes controllers create the load balancer, its security groups, the database volumes and the DNS-01 validation record outside the state.
Remove them while the cluster still runs, in this order:

1. Run `tofu destroy` in `terraform/aws-cluster`, which removes Argo CD so it no longer recreates them. Applications whose resources carry the pre-delete finalizer of the Calico chart remain as objects without a controller; they go away with the cluster.
2. Delete the Certificate, so cert-manager removes the TXT record `_acme-challenge.HOSTNAME` that it created in the hosted zone.
3. Delete the Traefik Service; the controller deletes the NLB and its security groups within about a minute.
4. Delete the volume claims and then the retained volumes.
5. Delete the platform inference credentials, which the server and the database operator created outside the state.
6. Run `tofu destroy` in `terraform/aws`.

The destroy keeps the [stored certificate](#stored-certificate) `tls-certificate`, which the operator registered outside the state, so a rebuild of the environment with the same hostname reuses the certificate and requests none from Let's Encrypt.
It costs 0.40 USD per month while it exists.
For a complete removal, or to have the next deployment request a new certificate, delete it after step 6, when no External Secrets controller can save it again:

```bash
aws secretsmanager delete-secret --region REGION --secret-id tls-certificate --force-delete-without-recovery
```

Delete it without recovery in every environment: Let's Encrypt can issue the certificate again, and while the secret is scheduled for deletion, the secret script stops and a deployment cannot restore the certificate.

From `terraform/aws`, steps 2 to 5 are:

```bash
kubectl delete certificate -n trove trove-main-tls-cert   # cert-manager removes the TXT record
kubectl delete service -n trove traefik   # the controller deletes the NLB and its security groups
kubectl delete pvc -n trove --all         # trove-ebs retains the volumes
aws ec2 describe-volumes --region "$(tofu output -raw region)" \
  --filters Name=tag:ebs.csi.aws.com/cluster,Values=true "Name=tag:Environment,Values=$ENVIRONMENT" \
  --query 'Volumes[].VolumeId' --output text
aws ec2 delete-volume --region "$(tofu output -raw region)" --volume-id VOLUME_ID   # for each listed volume
aws s3 rm "s3://$(tofu output -raw artifact_bucket)" --recursive
python3 ../../tools/remove_aws_platform_credentials.py --region "$(tofu output -raw region)" \
  --namespace "$(tofu output -raw inference_platform_namespace)" \
  --recovery-window-days "$(tofu output -raw secret_recovery_window_days)"
```

[The removal script](tools/remove_aws_platform_credentials.py) deletes only the secrets named `trove-ENVIRONMENT-inference-platform-` followed by a credential UUID, with the recovery window of the deployment's other secrets: at once in the dev environment, where it also deletes those already scheduled for deletion, and after `secret_recovery_window_days`, seven days by default, in the others.
A rebuild with the same environment name within that window needs these secrets deleted without recovery first, because the first credential of a route has the same name again.
It then lists every secret with that prefix that remains, in the dev environment also those scheduled for deletion, and exits with 1 when one remains.

The backup bucket is versioned, so `aws s3 rm` leaves its versions.
Only the provisioning role may delete versions.
It removes every version and delete marker in batches of at most 1,000, the limit of `delete-objects`, and stops at the first failed listing or deletion, whose errors it prints:

```bash
set -o pipefail
bucket=$(tofu output -raw backup_bucket)
while aws s3api list-object-versions --bucket "$bucket" --max-items 1000 --output json \
    --query '{Objects: [Versions, DeleteMarkers][][].{Key: Key, VersionId: VersionId}}' |
  jq '{Objects: (.Objects // [])[:1000], Quiet: true}' > versions.json &&
  jq -e '.Objects | length > 0' versions.json > /dev/null; do
  if ! aws s3api delete-objects --bucket "$bucket" --delete file://versions.json --output json > result.json ||
    ! jq -s -e '(.[0].Errors // []) | length == 0' result.json > /dev/null; then
    cat result.json
    break
  fi
done
rm -f versions.json result.json
```

Deleting the volumes and emptying the buckets remove study data, artifacts and their backups; copy what must be kept, and the source identity keyring, first.
A bucket is not deleted while it holds objects.
Outside the dev environment, Secrets Manager keeps deleted secrets recoverable for seven days, and a new apply within that time needs them restored with `aws secretsmanager restore-secret` and imported.
If a spend limit stage has stopped the cluster's controllers, scale the node group up after the account setup's resume step before removing these resources.
AWS removes the deployment function's network interfaces some minutes after the function, so the destroy in `terraform/aws` can wait on its security group.

After the destroy, these keep billing:

- The hosted zone and the state bucket, which belong to the account setup.
- EBS volumes, snapshots and objects that were not deleted with the commands above.
- The TXT record `_acme-challenge.HOSTNAME` in the hosted zone if the Certificate was not deleted first; delete it in Route 53.
- The stored certificate `tls-certificate` until it is deleted as described above.
- The artifact and backup buckets while they hold objects; the destroy then stops with an error and leaves them.

