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

A deployment follows these steps:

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
[`tofu-operator.sh`](aws/account/tofu-operator.sh) and [`kubectl-operator.sh`](aws/account/kubectl-operator.sh) run OpenTofu, kubectl or Helm through it, for example `./tofu-operator.sh DIRECTORY --setup plan -out=deployment.tfplan` or `./kubectl-operator.sh KUBECONFIG kubectl get nodes`. The AWS infrastructure operator validates each saved plan when planning and again before applying it. It creates a private `PLAN.trove-receipt` alongside the plan, binding the plan bytes to the checkout, configuration, provisioning account, role and region, initialized backend and workspace, planning mode and variable inputs. Keep both files at their original paths until apply, together with the original variable files and environment inputs. Preserve the exact deployment Lambda ZIP generated during planning at `.terraform/deploy-function.zip` when the runtime is enabled. The operator checks its bytes against the saved plan’s source code hash before apply. The private `.trove-plan-ledger/` directory in each AWS configuration records issuance and consumption independently of the sidecar. Apply records consumption before running OpenTofu, so a failed apply requires a new reviewed plan and restoring a sidecar cannot replay a consumed receipt.
The operator scripts use the environment `dev` unless `TROVE_ENVIRONMENT` names another one.
For deployment secret provisioning and certificate verification, set `EXPECTED_ENVIRONMENT` from the approved deployment record, independently of the wrapper setting.
Pass it as `--environment` even for the default environment, for example `--environment dev`.
For other environments, export the matching `TROVE_ENVIRONMENT` before starting the wrapper.

Ordinary setup orchestration uses `tofu-operator.sh DIRECTORY --setup plan -detailed-exitcode -out=PLAN` and, after approval of that saved plan, `tofu-operator.sh DIRECTORY --setup apply PLAN`. Exit codes zero and two indicate valid plans with no changes or with changes, respectively. The setup validator permits creation and in-place updates only, refuses a fenced or disabled runtime, and rejects removal, replacement, import or recreation of missing resources. Existing infrastructure with missing lifecycle flags requires separate validated reconciliation. A refresh-only setup step also uses a reviewed saved plan, with `-refresh-only` on the planning command. Change an applied recovery policy separately, using `--policy-change --desired-policy '{"mode":"bounded","window_days":14}' plan -out=PLAN` and, after approval, the same desired policy with `apply PLAN`. The explicit policy must match the plan and its receipt. Refresh and runtime rebuild plans must preserve the applied policy.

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

## Provisioning

The configuration runs in an account prepared by the [account setup](#account-setup), which provides the provisioning role `trove-ENVIRONMENT-deployer`, the permission boundary `trove-ENVIRONMENT-boundary`, the public hosted zone and the state bucket `trove-ENVIRONMENT-tofu-state-ACCOUNT`.
Every role the configuration creates is named `trove-ENVIRONMENT-...` and carries that boundary.
All resources carry the tags `Project=Trove` and `Environment=ENVIRONMENT`.

Trusted AWS provisioning requires the reviewed setup integration for the retained certificate store, application secrets, candidate staging and certificate activation. Complete its review before trusted environment setup. The setup integration follows this order with the environment's provisioning role:

1. Validate the environment and private deployment record, provision or verify the retained certificate store through the reviewed setup workflow, and supply its exact `certificate_secret_arn` before infrastructure planning. The isolated TLS rehearsal skips the retained store.
2. Prepare the ignored `backend.hcl` and `terraform.tfvars` site configuration in `TroveInfrastructure/terraform/aws` with the state bucket, hosted zone, allowed API addresses and the verified certificate ARN where applicable. Initialize OpenTofu and use the reviewed setup plan and apply procedure.
3. Refresh the infrastructure outputs once after the first apply through a reviewed saved refresh-only plan. EKS creates its private API interfaces with the cluster, and a refresh records their addresses in the `kubernetes_api_private_ips` output. Until it has run, a plan of the [cluster configuration](terraform/aws-cluster) stops with `The ../aws outputs lack the API or endpoint addresses; review and apply a saved refresh-only plan there first.`
4. Provision application secrets through the reviewed setup integration after the infrastructure containers exist. The retained certificate was verified before infrastructure planning and remains outside the deployment-secret lifecycle.
5. Write the environment kubeconfig using the `credentials_command` output. Continue with [Certificate Bootstrap](#certificate-bootstrap) and [Argo CD and Site Values](#argo-cd-and-site-values).

The operator requires a full refreshed plan saved with `-out` for infrastructure changes.
The check block `deploy_function_not_blocked` reads the exact deployment function and reports if its reserved concurrency is zero. An absent function can report a lookup warning before first creation or after runtime removal.

The application secret helper used by setup generates the values listed under [Identity and Storage](#identity-and-storage), except `identity-provider-credentials`, `inference-provider-key` and `directory-credentials`, and passes each to the AWS CLI on standard input, so no value appears in the OpenTofu state, files, command arguments or output.
A rerun keeps existing values.
Secret replacement requires a separately reviewed setup operation and the consuming component must pick up the new value, for example a database password through its database.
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
| `system:serviceaccount:external-secrets:external-secrets-sa` | `secretsmanager:GetSecretValue` on the exact application secret ARNs for this deployment. |
| `system:serviceaccount:trove:trove-certificate-publisher` | `secretsmanager:DescribeSecret`, `secretsmanager:ListSecretVersionIds`, `secretsmanager:GetSecretValue`, `secretsmanager:PutSecretValue` and `secretsmanager:UpdateSecretVersionStage` on the independently configured exact certificate store ARN. Absent in `tlsrehearsal`. |
| `system:serviceaccount:cert-manager:cert-manager` | `route53:ChangeResourceRecordSets` on the hosted zone, limited to the TXT record `_acme-challenge.HOSTNAME`, `route53:ListResourceRecordSets` on the hosted zone and `route53:GetChange`. |
| `system:serviceaccount:trove:trove-db` and `system:serviceaccount:trove:keycloak-db`, one role each | `s3:ListBucket` on the backup bucket, and `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/databases/CLUSTER*` of its own cluster. Barman Cloud checks the bucket with HeadBucket, which needs `s3:ListBucket` without a prefix condition, so each role can list the key names of the whole bucket. |
| `system:serviceaccount:trove:trove-artifact-cleanup` | `s3:GetBucketVersioning` on `arn:aws:s3:::BUCKET`, `s3:ListBucket` on it limited to the prefixes `study-export-archives/` and `derived/`, and `s3:DeleteObject` on `arn:aws:s3:::BUCKET/artifacts/*`, `arn:aws:s3:::BUCKET/study-export-archives/*` and `arn:aws:s3:::BUCKET/derived/*`. It cannot read or write objects. |
| `system:serviceaccount:trove:trove-artifact-backup` | `s3:ListBucket` on the artifact and backup buckets, `s3:GetObject` on `arn:aws:s3:::BUCKET/*`, `s3:PutObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::BACKUP_BUCKET/artifacts/*` and `arn:aws:s3:::BACKUP_BUCKET/keyring-versions/*`, and `secretsmanager:DescribeSecret` on the `source-identity-keyring` secret. |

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
Its bucket policy denies writing and deleting objects to every principal except the three backup roles above and the provisioning role, denies version deletion except by the provisioning role, and denies requests without TLS.
The policy uses the exact account-qualified, root-path IAM role names declared by the configuration, independently of the created workload roles.
The exceptions only limit the deny; the workload policies still grant the individual actions and prefixes.
The backup bucket is versioned and keeps noncurrent versions for seven days, as described under [Backups](#backups).
The S3 interface endpoint's policy admits requests only to the artifact, backup and recovery journal buckets and reads of the ECR image layer bucket `prod-REGION-starport-layer-bucket`, from which nodes pull the EKS add-on images.
With private DNS, requests in the VPC to the regional S3 names of this region pass the endpoint, and a request to another bucket fails with `403 AccessDenied`, for example an agent update on the Session Manager instance.
Requests to other names, such as another region's, leave through the NAT gateway, so the limit holds for the pods whose NetworkPolicies admit only the endpoint addresses: the server, the artifact cleanup, the database pods and the artifact copy.
The server and cleanup roles have no access to it, and the database backup roles have none to the artifact bucket.
See [S3 permissions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_s3.html), [HeadBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadBucket.html), [S3 Versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html), and [Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html).

Set `S3_AUTH_MODE=aws-web-identity`, `S3_BUCKET`, and `S3_REGION` through the AWS application overlay.
The IRSA webhook supplies `AWS_ROLE_ARN` and the projected file identified by `AWS_WEB_IDENTITY_TOKEN_FILE`.
Leave `S3_ENDPOINT`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `AWS_ENDPOINT_URL`, `AWS_ENDPOINT_URL_STS` and `AWS_ENDPOINT_URL_S3` unset.

OpenTofu creates these Secrets Manager secrets without values. The reviewed setup integration provisions all but `identity-provider-credentials`, `inference-provider-key` and `directory-credentials` before synchronization, as described under [Provisioning](#provisioning).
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

### Stored Certificate

The independent environment store `tls-certificate` contains one JSON value with `tls.crt` and `tls.key`. OpenTofu manages only the publisher role, reads store metadata and leaves all certificate values outside its state. The publisher uses the regional Secrets Manager endpoint and the standard Secrets Manager encryption key.

The operator owns registration in the store's tags. `Environment` and `Hostname` identify the intended deployment, and `managed-by` must equal `external-secrets`. `ActiveGeneration`, `ClusterUID` (the `kube-system` namespace UID), and `ServingSecretUID` (the `trove/trove-main-tls-secret` UID) identify the only active publishing target. `ServingBootstrap` is `empty` for an explicitly authorized first-use target or `ready` for a target seeded with a verified current pair. The provisioning identity owns all eight tags, including `BootstrapIntent`, which must exactly equal `registered:<generation>:<clusterUID>:<servingSecretUID>:<empty|ready>` for an active registration. The independent private deployment record pins the complete ARN, current version, public leaf fingerprint and registered generation. An ARN change, missing history or inconsistent tags require a reviewed recovery procedure.

### Certificate Bootstrap

Trusted certificate activation requires the reviewed setup integration and the verified published server image containing `publish-certificate`. The following stages define the required setup contract for the provisioning identity and its operator approval steps. The initial cluster configuration is closed. It stages the [publisher component](infrastructure/components/certificate-publication) suspended, omits the [platform Certificate](infrastructure/components/certificate-issuance), disables Traefik's Deployment and public Service, removes the platform ingress routes and Keycloak workloads, and selects the [closed apps overlay](apps/closed). This overlay retains the Argo CD Application so it can prune existing consumer workloads. The isolated `tlsrehearsal` environment keeps its existing test issuer and consumers separate from the trusted publisher.

The infrastructure input `certificate_secret_arn` is the exact ARN of the independently verified retained store. The cluster inputs follow this stage contract:

| Stage | `certificate_generation` | `certificate_serving_ready` | `certificate_candidate` |
| --- | --- | --- | --- |
| Closed setup and candidate staging | Unset | `false` | Unset |
| Registered issuance or recovery | Registered `ActiveGeneration` | `false` | Verified immutable candidate |
| Verified readiness | Same registered generation | `true` | Same verified candidate |
| Isolated rehearsal | Unset | `false` | Unset |

The candidate object maps `revision` to `sourceRevision`, `server_digest` to `images.server.digest`, `web_digest` to `images.web.digest`, `fhir_validator_digest` to `images.validator.digest`, `document_extractor_digest` to `images.authoring.digest`, and `fhir_validator_identity` to `validatorIdentity` in the publication evidence. After applying the closed setup, the reviewed setup integration stages that candidate in the root and the suspended publisher before supplying the candidate object and registered generation to Terraform. The operator alone confirms readiness and supplies the final ready input after verifying the serving record.

1. With the environment's provisioning role, verify the intended account, region, hostname, exact retained store ARN and current version against the private environment record. Check chain, validity, hostname, key match and recorded fingerprint in memory. Refuse deletion in progress, ambiguous metadata or versions, missing history, or an unexpected store. Create an empty store only for independently authorized first issuance. Record its ARN and set the `Environment`, `Hostname` and `managed-by=external-secrets` tags before planning `terraform/aws`.
2. Before migrating a live deployment, stop legacy certificate transfers and issuance and fence outstanding publisher jobs. When the existing root revision predates the gates, the approved operator must hold external access and consumer workloads closed independently until the new gated revision has synchronized. Record the current stored and serving pairs and reconcile differences. Close the consumer gate and confirm the public Service, ingress, and consumer workloads have been removed, including prior realm-import hooks or jobs, before registering an empty target. For a rebuild, prove the old generation cannot stage or promote another candidate before registering the new cluster.
3. Apply the infrastructure with the exact `certificate_secret_arn`. Bootstrap the cluster from a reviewed revision containing these gates. Leave `certificate_generation` and `certificate_candidate` unset and set `certificate_serving_ready=false`. Set the root to the approved published candidate through the existing deployment procedure. Wait for the closed root and infrastructure Applications to synchronize and confirm the suspended CronJob has the exact candidate server digest; all consumer exposure stays closed at this stage. The two TLS Secrets are operator-owned, outside Git and Argo CD.
4. Against the independently verified cluster, seed absent `trove-main-tls-issued` and `trove-main-tls-secret` from the same verified current pair. Add the cert-manager Certificate name and issuer annotations to the issuance Secret only (`trove-main-tls-cert`, `letsencrypt-prod`, `ClusterIssuer`, `cert-manager.io`). For a seeded serving pair, set `trove.schmiedmayerlab.org/tls-generation` to the registered generation and `trove.schmiedmayerlab.org/tls-version` to the exact verified `AWSCURRENT` version ID. For first issuance, precreate the named targets with empty TLS fields only under explicit first-use authorization and verify the adapter's empty-target annotation contract. On retry preserve matching material and stop on conflicting or replaced targets. Read both back and record their identities without logging values.
5. The provisioning identity registers `ActiveGeneration`, `ClusterUID`, `ServingSecretUID`, `ServingBootstrap` and the matching `BootstrapIntent`. Use `ready` only for a previously verified seeded pair and `empty` only for an independently authorized empty history and target. Read all eight tags back, compare both live UIDs, the verified version or authorized empty state, and seeded pairs and annotations. Set `certificate_generation` to the registered value and `certificate_candidate` to the independently verified candidate's full `sourceRevision`, `images.server.digest`, `images.web.digest`, `images.validator.digest`, `images.authoring.digest` and `validatorIdentity`, using the corresponding [site inputs](terraform/aws-cluster/terraform.tfvars.example). Keep `certificate_serving_ready=false`. Activation reads the actual root and infrastructure Applications and the rendered publisher CronJob and requires their synchronized revision and images to agree with the immutable candidate. The activation marker retains the reviewed inputs at its original indexed state address. A separate in-place refresh resource forces candidate evidence and certificate registration reads during every active apply, including saved plans and retries. The fresh store metadata must match all eight tags from the plan, including the exact generation, bootstrap state, both target UIDs and confirmed registration intent. Immediately before applying, recheck the actual cluster and serving Secret UIDs against the registration, verified store version and intended bootstrap state. Prevent concurrent deployment or registration writes throughout the sequence. The Certificate can now start issuance; automatic publication is still suspended.
6. For an empty registration, wait for the intended Certificate to issue and obtain approval for one explicit first-use Job. The publisher CronJob remains suspended throughout this operation. Recheck the active registration, UIDs, root and infrastructure revisions and digests; inspect the actual CronJob's generation, suspended state and exact candidate server image. Prepare the Job manifest using the existing template, for example from the environment's provisioning wrapper with a reviewed unique job name:

   ```bash
   kubectl get cronjob -n trove trove-certificate-publisher -o json > "$PUBLISHER_SNAPSHOT"
   kubectl get --raw /apis/batch/v1/namespaces/trove/jobs > "$PUBLISHER_JOBS_SNAPSHOT"
   kubectl get --raw /api/v1/namespaces/trove/pods > "$PUBLISHER_PODS_SNAPSHOT"
   python3 ../../tools/prepare_certificate_first_use.py \
     --cronjob "$PUBLISHER_SNAPSHOT" --jobs "$PUBLISHER_JOBS_SNAPSHOT" \
     --pods "$PUBLISHER_PODS_SNAPSHOT" --candidate candidate.json \
     --generation "$CERTIFICATE_GENERATION" --name "$FIRST_USE_JOB" \
     --environment "$TROVE_ENVIRONMENT" --hostname "$TROVE_HOSTNAME" \
     --arn "$CERTIFICATE_ARN" --region "$AWS_REGION" > "$FIRST_USE_JOB_FILE"
   ```

   The preparation helper runs locally and creates a deterministic Job manifest with `command: ["./TroveServer", "publish-certificate"]` and `args: ["--first-use"]`. It requires a suspended publisher with the verified server digest and exact literal environment values from the independent deployment record. Supply the pinned certificate store ARN as `CERTIFICATE_ARN`. The scheduled CronJob has no first-use arguments. The operator reviews the exact resulting manifest and verifies its server image digest, command, arguments, environment and service account against the authorized candidate and registration. Submit that exact manifest only after approval. No Job is generated or run automatically from an empty registration. Wait for this Job and any other active attempts to finish, verify the published pair against `AWSCURRENT`, both UIDs and both serving annotations, and confirm the endpoints will use the verified pair before opening the gate.
7. The provisioning identity alone confirms `ServingBootstrap=ready` and the matching state-bound `BootstrapIntent` after verifying the authorized first-use publication. For a ready seeded or newly published pair, set `certificate_serving_ready=true` and plan with the same verified candidate. Immediately before applying that plan, the operator reads all eight registration tags and both live UIDs again, verifies the serving generation and `AWSCURRENT` version annotations against the verified stored pair, and confirms no other publication attempt is active. The activation apply rechecks the registration snapshot before changing the root. This opens the consumer gate and unsuspends scheduled renewal. Reconcile and verify the resulting live gateway and consumers. To close the gate independently, unset `certificate_generation` and set `certificate_serving_ready=false`; confirm the resulting resources and outstanding jobs are closed before changing registrations. The publisher cannot change registration metadata.

The publisher mounts the issuance Secret read-only at `/var/run/trove/tls-issued/`, with an optional volume so recovery of an already promoted durable version can proceed without issuance files. New issuance still requires a valid pair. The command is `./TroveServer publish-certificate`. The site sets `TROVE_ENVIRONMENT`, `TROVE_TLS_HOSTNAME`, `TROVE_TLS_SECRET_ARN`, `TROVE_TLS_ACTIVE_GENERATION` and `AWS_REGION`; IRSA supplies `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`. The Kubernetes service account may get `kube-system` and get/patch the named serving Secret.

The reviewed setup integration must implement the validation, fencing, retained-store and application-secret ordering, candidate staging, explicit Job approval, registration transition and retry contract above. Trusted setup and activation require that integration and its review.

### Certificate Verification

Before planned removal and after issuance, renewal, or rebuild, verify that the stored version carries `AWSCURRENT`, the independent metadata and actual cluster and serving target agree, the serving Secret’s `trove.schmiedmayerlab.org/tls-generation` and `trove.schmiedmayerlab.org/tls-version` annotations match the registration and `AWSCURRENT` version, and the stored and serving TLS pairs match in memory. Verify chain, hostname, validity and key match. Check the serving Secret resource version before and after the comparison. Verify the public fingerprints at each endpoint under [Certificates and TLS Routes](#certificates-and-tls-routes). A rebuild outside the renewal window must have no new platform CertificateRequest. Record only the exact ARN, generation, version, UIDs, public fingerprints, request counts and check outcomes. A mismatch, an uncertain operation or a failed read blocks planned removal.

### Certificate Issuer

Development, staging and production use the trusted Let's Encrypt production issuer and retain their certificates in Secrets Manager.
Trove staging is a long-running prerelease environment with bounded data. Leave `staging_certificate` false there.
The setting names the Let's Encrypt staging endpoint, which issues untrusted certificates.

Use the [local certificate fixtures](tools/tests/test_aws_certificate.py) for renewal and interruption tests. They keep synthetic certificate material in memory.
A cloud rehearsal requires a separately approved disposable environment with its own account, hosted zone, cluster and operator.
The [AWS configuration](terraform/aws) reserves `environment = "tlsrehearsal"` and the hostname `tlsrehearsal.<zone>` for this purpose. Leave `hostname` unset.
Only that environment accepts and requires `staging_certificate = true` in the [cluster configuration](terraform/aws-cluster).
The cluster name, hostname and infrastructure output must agree. Use a bootstrap revision and candidate containing both rehearsal components.

The [infrastructure component](infrastructure/components/staging-certificate) removes the production issuer. The trusted certificate-publication component and role are unavailable in this environment.
It creates `trove-rehearsal-tls-cert` and, together with the [application component](apps/components/staging-certificate), routes all five consumers to `trove-rehearsal-tls-secret`.
The DNS solver uses the rehearsal hostname. The provisioning helper skips the trusted certificate store. Leave `certificate_secret_arn` and `certificate_generation` unset.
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
Check the issuance history for the exact hostname over the last seven days using [crt.sh](https://crt.sh) or the [Cert Spotter API](https://sslmate.com/help/reference/ct_search_api_v1).
Obtain separate approval for the environment, account, cluster, hostname and renewal.
Through that environment's operator wrapper, confirm the approved context and endpoint, the production ClusterIssuer `letsencrypt-prod`, the hostname and the serving Secret `trove-main-tls-secret`.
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

With bounded recovery, the [infrastructure overlay](infrastructure/aws/backup.yaml) backs up both database clusters and the artifacts to the backup bucket from the `backup_bucket` output.

Set `recovery_policy` in `terraform/aws` to choose the application recovery configuration.
The default is `{ mode = "bounded", window_days = 14 }`.
The same database recovery window applies to both database clusters, independently of the sizing overlay.
Dev alone supports `{ mode = "disposable" }`, which omits the database backup schedules, WAL archiving and the artifact backup CronJob.
Use this setting for isolated development fixtures.
Changing the mode keeps the backup bucket, its versioning and key resources in place.
The existing backup bucket lifecycle continues to expire noncurrent versions after seven days.
Changing the database recovery window can change Barman's retention of existing archives, so review the retained backups before changing it.

The pinned CloudNativePG 1.30.1 (chart 0.29.1) still accepts the built-in `barmanObjectStore` backup, which is deprecated since 1.26 and which the CloudNativePG documentation announces for removal in 1.32.0.
It runs the Barman Cloud tools of the PostgreSQL image, and the pinned minimal PostgreSQL images do not contain them.
The clusters therefore use the [Barman Cloud plugin](https://cloudnative-pg.io/plugin-barman-cloud/), installed by the [`barman-cloud-plugin` Application](argocd-apps/aws/barman-cloud-plugin.yaml) from chart 0.9.0 (plugin 0.16.0) next to the operator in `cnpg-system`.
The plugin requires CloudNativePG 1.30 or later and cert-manager, which issues the certificates between the operator and the plugin.
It adds a sidecar with the Barman Cloud tools to each database pod; the `infrastructure` Application waits for it in a later sync wave.

| What | Schedule | Where in the backup bucket | Retention |
| --- | --- | --- | --- |
| WAL of `trove-db` and `keycloak-db` | Continuously, at least every five minutes while the database writes | `databases/SERVER/wals/` | Configured recovery window (14 days by default) |
| Base backups of both clusters | Daily at 03:00 (`trove-db`) and 03:15 UTC (`keycloak-db`), and once when the cluster is created | `databases/SERVER/base/` | Configured recovery window: the plugin keeps the base backups and WAL needed to recover to any point in that window |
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
OpenTofu protects its secret container from destruction. Retained data also depends on preserving the required secret versions.
Approved retirement must account for every dependent backup before deleting keys. The dev deletion window is zero days.
Production also needs an escrow copy of the keyring outside this deployment.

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
After the check, remove the two restore clusters and delete the volumes individually identified as belonging to those test clusters:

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

4. Check the server name it archives under and its `ContinuousArchiving` condition. Preserve the lost cluster’s retained volume until recovery has been verified and its disposal approved:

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
An Application is healthy only after its children are synchronized and healthy. The closed root stages the suspended publisher and independent infrastructure. Once consumers are enabled, their health requires the application secrets, serving certificate and published images.
The AWS health check for the CloudNativePG `Database` waits for the database extension before the schema Job runs.

The committed AWS overlays hold placeholders for every account-specific value.
The cluster configuration reads the values from the outputs of the infrastructure configuration's state and writes them into the root's `spec.source.kustomize.patches`, rendered from [`site-patches.yaml.tftpl`](terraform/aws-cluster/site-patches.yaml.tftpl): hostname, region, hosted zone, VPC, cluster name, role ARNs, buckets, subnets and Elastic IP allocations, the NetworkPolicy addresses and the overlay paths.
The variable `overlay` selects `aws-dev`, the development sizing, or `aws`.
The variable `identity_provider` adds sign-in through an identity provider, as described under [Identity Provider](#identity-provider), the variable `team_invitation_domains` lists the email domains of [team invitations](#team-invitations), and the variable `inference_provider` adds the deployment's [inference provider](#inference-provider).
The variable `staging_certificate` must match the environment, as described under [Certificate Issuer](#certificate-issuer).

After [provisioning](#provisioning), the reviewed setup integration performs the following cluster steps with the provisioning role in `TroveInfrastructure/terraform/aws-cluster`:

1. Copy `backend.hcl.example` to `backend.hcl` and `terraform.tfvars.example` to `terraform.tfvars`, and set the state bucket, the region and the commit that the root starts from. Git ignores both files. In the production API setting, start the port forward and set `kubernetes_api_url`.
2. Run `../../aws/account/tofu-operator.sh . init -backend-config=backend.hcl`.
3. Run `../../aws/account/tofu-operator.sh . plan -target=helm_release.argocd -out=argocd.tfplan`, review it, then run `../../aws/account/tofu-operator.sh . apply argocd.tfplan` to install Argo CD. Its resource definitions are required to plan the project and root.
4. Run `../../aws/account/tofu-operator.sh . plan -out=cluster.tfplan`, review the plan, and run `../../aws/account/tofu-operator.sh . apply cluster.tfplan`. The operator binds the cluster plan to the current infrastructure state and checks that the runtime remains enabled, unchanged and open immediately before apply.

After the first apply, the children stay at the placeholder revision `DEPLOYMENT_REVISION` and do not synchronize until the operator command under [Revision and Image Digests](#revision-and-image-digests) has run; this state is expected and is no failure.

`make validate` renders the overlays locally, and `python3 tools/render_charts.py argocd-apps/aws DIRECTORY` renders their charts the way Argo CD does.
The [deployment tests](tools/tests/test_deployment.py) render the root with test site values and annotations and then each child, and fail on any remaining placeholder.

Apply again after the infrastructure outputs change, for example when EKS replaces its private API interfaces during a version update or a spend limit stage has released the load balancer addresses: review and apply a saved refresh-only plan through the AWS infrastructure operator, then plan and apply here.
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
The provider-only command checks the wrapper environment against the source identity keyring tag. It needs no certificate access or separate `--environment` argument.
The script reads the key from standard input, here from the macOS Keychain, and passes it to the AWS CLI on standard input.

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

Write the password to `directory-credentials` before applying `directory`, without placing it in a file or command argument, for example from the macOS Keychain. Without a value, the ExternalSecret `trove-directory-credentials` in sync wave -1 does not become healthy and holds the synchronization of the `infrastructure` Application.

```bash
security find-generic-password -w -s KEYCHAIN_ITEM \
  | python3 -c 'import json, sys; print(json.dumps({"password": sys.stdin.read().rstrip("\n")}))' \
  | aws secretsmanager put-secret-value --region REGION --secret-id directory-credentials --secret-string file:///dev/stdin
```

The server reads the password from `/run/secrets/directory/password` at start, so a changed password applies after the server pods restart. It does not appear in the repository, the rendered manifests, the site values or the OpenTofu state.

## Revision and Image Digests

Normal candidate deployment requires an enabled, unfenced runtime. During fenced runtime recreation the normal root installation is blocked and the automated deployment function has no EKS access entry. Keep manual candidate deployment paused until the separate recovery bootstrap and qualification are approved.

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

### Restriction Journal Storage

The independent restriction journal uses one private general-purpose S3 bucket per environment, with a generated `trove-ENVIRONMENT-journal-` name exposed as `recovery_journal_bucket`.
The AWS root owns six persistent resources: the bucket, public access block, bucket-owner-enforced ownership, AES256 encryption, versioning and bucket policy.
They share the existing S3 interface endpoint and require no additional cluster, endpoint, IAM role, KMS key or backup copy.

The static usage estimate below assumes 10,000 restrictions per month, two 2 KiB records per restriction, successful conditional creates with exact readback, and one full verification of the first month's history in an initially empty generation.
The request counts follow [the journal implementation](../TroveServer/Sources/TroveServer/Core/Recovery/RecoveryJournal.swift): each new reservation reads its predecessor except at sequence one, each result reads its reservation, both writes read back, and history verification reads every record, lists twice and probes the next two keys.
The 2 KiB average is an assumption. The encoded sizes and workload require measurement during qualification.

| Usage | Quantity | Rate in USD | Monthly USD |
| --- | ---: | ---: | ---: |
| S3 Standard retained records, billed for a full month | 39.06 MiB | 0.023 per GiB-month | 0.00088 |
| Conditional PUT | 20,000 | 0.005 per 1,000 | 0.10000 |
| GET, including the verification and absence probes | 60,001 | 0.0004 per 1,000 | 0.02400 |
| LIST, two passes of 20 pages | 40 | 0.005 per 1,000 | 0.00020 |
| Existing interface endpoint, record bodies | 156.25 MiB | 0.01 per GiB | 0.00153 |
| Total | | | 0.12660 |

This is approximately $0.0042 per day for this scenario using [S3 pricing](https://aws.amazon.com/s3/pricing/) and [PrivateLink pricing](https://aws.amazon.com/privatelink/pricing/).
There is no fixed bucket charge. Retained generations, retries, collisions, additional verification, request and listing bytes, and retirement inventory add to usage.
The adapter permits up to 4 MiB per record, so 20,000 such records alone could retain 78.125 GiB ($1.80 per month for storage alone).
Complete history verification currently limits a generation to 100,000 objects, 2,000 pages and 64 MiB of history. A 2 KiB average fills the byte limit after 32,768 records (16,384 sealed restrictions), even with no retries or additional records. Before reaching a limit, require a verified baseline and a reviewed bounded retirement or streaming replay procedure. Never expire journal history based solely on age.

## Deployment Removal

### Persistent Environment Resources

The two existing OpenTofu roots and backend keys own the infrastructure and the cluster configuration.
The `terraform/aws` root protects the artifact, backup and recovery journal buckets and their public access blocks, encryption and policies, the journal ownership controls, both recovery buckets' versioning, the backup lifecycle configuration, and the managed Secrets Manager containers with `prevent_destroy`.
All three buckets disable forced deletion. The artifact bucket stays unversioned and backup retention is unchanged.

The journal stores independent restriction records under `recovery-journal/ENVIRONMENT_UUID/DATASET_GENERATION_UUID/`, with `reservations/` and `results/` subpaths.
Workloads have no journal access by default. The provisioning role can inspect retained objects and versions. The bucket policy prohibits object creation when closed, deletion (including versions and delete markers), replication writes, lifecycle expiry, changes to protected bucket settings and unencrypted transport. Every permitted PUT must supply `If-None-Match: *` and `AES256` server-side encryption. Multipart creation and copy cannot bypass those requirements.
A nullable `recovery_journal_binding` accepts the two canonical lowercase UUIDs for bounded development qualification. Its candidate permissions admit only the server role to list precisely that prefix and read or create records within the two subpaths, and are withheld when runtime access is fenced. The operator requires a separately reviewed setup plan to create the journal. It validates the exact closed policy when the generated bucket identity is known during planning. For a deferred identity and policy, the saved-plan receipt requires a post-creation readback. After creation and before subsequent infrastructure or cluster saved-plan operations, the operator reads the closed policy and verifies that S3 reports no lifecycle or replication configuration for the exact environment bucket. A missing policy, an existing configuration or an unsuccessful read blocks saved-plan operations. Require successful readback before proceeding with any other runtime action, including manual or automated candidate deployment. The operator refuses a non-null binding until independently verified activation is supported. The application configuration has no journal activation wiring.
The Swift adapter validates canonical record keys, checksums, typed records and writer epochs. S3 policies enforce conditional creation and access permissions. Independently verify missing-object responses with scoped ListBucket permission, denied deletion and overwrite, complete history and stale-writer exclusion before activating the journal. The account boundary denies Object Lock, and a privileged account or provisioning principal can change the bucket policy. Independent authority and writer fencing remain required to resist privileged rollback or stale sessions.

A full destroy or replacement of a protected resource fails during planning while its resource block and lifecycle rule are present.
Before applying infrastructure changes, review the complete plan for persistent resource address changes, replacements, missing configurations, policy removal or weakened settings. Removing a resource block also removes its lifecycle protection. Out-of-band deletion and in-place policy or retention changes require separate controls.
`runtime_enabled` controls the replaceable AWS resources and defaults to `true`. Runtime resources keep their original OpenTofu addresses and runtime outputs are absent while it is disabled. The AWS cluster configuration refuses to operate against that state. While access is fenced it also refuses normal Argo CD, site and root Application installation; cluster removal can still use the provisioning role.
`runtime_access_fenced` defaults to `false`. Setting it to `true` removes the public A record and the deployment function's EKS access entry, restricts artifact and backup writes and deletions to the provisioning role, and keeps the journal closed to workloads. The bucket policies remain attached and the provisioning role retains cluster administration.
Do not use targeted plans or state changes to circumvent this protection.

### Runtime Rebuild

Keep the existing environment, account setup, backend keys, bucket objects, secret values and stored certificate. Use the following sequence for an approved rebuild after recovery and certificate qualification.

1. Verify account, region and environment identity, backend state lineage, persistent resource identities, the running revision and image digests, and costs. Drain uploads, stop application writes, imports, cleanup and automated deployments, and verify a coordinated checkpoint for both databases, their WAL, retained artifacts, required key versions and current restrictions. Verify the stored certificate and key privately, close the public consumers, suspend the publisher and establish independent old-publisher fencing before changing the registration or removing the cluster. Retain required log evidence and recovery copies before removing runtime resources.
2. With `runtime_enabled = true`, set `runtime_access_fenced = true` and review and apply the infrastructure plan. This transition permits only the two access removals and two bucket policy updates. Verify that the artifact and backup policies restrict writes to provisioning, the journal policy remains closed, public DNS and the deployment function's cluster access are removed, and that the provisioning role still reaches the Kubernetes API. DNS removal does not revoke cached names, direct load balancer access or existing sessions. Keep application traffic, database and credential writes, jobs and imports fenced separately, and invalidate or drain old sessions before reusing workload role names.
3. Remove the cluster applications and controller-owned load balancers, validation records and other replaceable resources while the cluster API and controllers work. Use `tofu-operator.sh ../../terraform/aws-cluster --cluster-teardown plan -destroy -out=cluster-off.tfplan`, then `tofu-operator.sh ../../terraform/aws-cluster --cluster-teardown apply cluster-off.tfplan` after reviewing and approving the removal. Verify the empty cluster inventory before disabling the runtime. Retained database volumes and snapshots remain recovery sources until restoration is verified and their individual disposal approved.
4. Set `runtime_enabled = false`, keeping `runtime_access_fenced = true`. Use `tofu-operator.sh ../../terraform/aws plan -out=runtime-off.tfplan` from `TroveInfrastructure/aws/account`. The operator requires the plan-time fence precondition to pass, all three existing bucket policy readbacks to be known and equal to their fenced configuration, and the persistent resource inventory to remain unchanged. Apply the reviewed saved plan through the same operator. Both cluster teardown and runtime removal recheck and bind the live bucket policies, the absence of journal lifecycle and replication configurations, and the absence of the hostname and deployment access entry immediately before apply. Verify that the buckets, policies, secret containers and both backend keys survive, and record remaining volumes, snapshots and storage charges.
5. Set `runtime_enabled = true` with the fence still applied. Review and apply the runtime creation plan through the operator, then refresh the infrastructure outputs for the new private API and endpoint addresses. Verify replacement role paths, trust, permissions and the new cluster issuer. Stop at the fenced runtime. Normal cluster installation and candidate deployment are unavailable in this recovery phase. The ordinary application overlays create database clusters, an internet-facing load balancer and scheduled workloads, and their WAL archival needs write access to the backup bucket. A separately reviewed recovery bootstrap must restore and qualify the retained data privately before application access can open.
6. Require verified restoration of both databases, current identity and restriction reconciliation, artifact integrity and decryption, retained credential references, valid TLS, the candidate image digests, fresh sign-in and sign-out, and revocation before approving access. The operator blocks reopening until it can verify and consume independent recovery authorization bound to this environment, the restored runtime and the exact access-reopening plan. The normal installation procedure must not be used to bypass recovery.

Runtime teardown retains the existing storage and secret charges. Budgets and account-level spend stops remain in force. A stopped environment requires explicit recovery before any rebuild step that depends on its controllers or blocked permissions.

### Approved Environment Retirement

Reserve the following procedure for permanent removal of an environment. It deletes data and credentials. Inventory the retained data, secret versions, objects, volumes and snapshots, verify any required recovery copies, then obtain explicit approval of the deletion scope, protection changes and retirement plan before executing any step.
Fence writers before removing data and keep keys while retained data still requires them. Apply the infrastructure access fence as in step 2 of Runtime Rebuild before cluster teardown. An approved retirement configuration must explicitly account for each protected resource and its safeguards before OpenTofu can remove them.

Kubernetes controllers create the load balancer, its security groups, the database volumes and the DNS-01 validation record outside the state.
Remove them while the cluster still runs, in this order:

1. From `terraform/aws-cluster`, plan removal with `../../aws/account/tofu-operator.sh . --cluster-teardown plan -destroy -out=cluster-off.tfplan` and apply the approved plan with `../../aws/account/tofu-operator.sh . --cluster-teardown apply cluster-off.tfplan`. This removes Argo CD so it no longer recreates the applications. Applications whose resources carry the pre-delete finalizer of the Calico chart remain as objects without a controller; they go away with the cluster.
2. Delete the Certificate, so cert-manager removes the TXT record `_acme-challenge.HOSTNAME` that it created in the hosted zone.
3. Delete the Traefik Service; the controller deletes the NLB and its security groups within about a minute.
4. Delete the approved volume claims and retained volumes, and empty the approved artifact and backup buckets. Retire the recovery journal separately as described below.
5. After retiring dependent data, delete the approved platform inference credentials, which the server and the database operator created outside the state.
6. Apply the separately reviewed retirement plan in `terraform/aws`.

Keep journal history through ordinary rebuild, restore and recovery-policy changes. Retire a generation only after verifying that no reachable checkpoint, pending operation, restore hold, retained volume or snapshot depends on it and that required tombstones and the independently anchored baseline survive.
Under the bounded recovery window, produce a reviewed inventory of exact journal key/version pairs, delete markers, outstanding multipart uploads, retained generations and their costs. Recheck the inventory, fence and absence of lifecycle and replication configurations before retiring an unreachable generation or the environment. Require `NoSuchLifecycleConfiguration` and `ReplicationConfigurationNotFoundError` from the respective read-only S3 APIs for the exact bucket and expected owner. Access denial or any other error blocks retirement. Use a separately approved policy change scoped to the precise retirement identity and versions; permit version-specific deletion only. Verify absence after removal, keep remaining history and restore its protections before reopening, and retire dependent keys last. Whole-bucket deletion also requires an approved change to the resource destroy guards. The ordinary runtime and backup cleanup procedures cannot retire journal history.

Runtime rebuild keeps the [stored certificate](#stored-certificate) outside OpenTofu state.
It costs 0.40 USD per month while it exists. Delete it only in a separately approved retirement after verifying the exact ARN, the last version, recovery requirements and the absence of consumers and publication attempts.

Set `CERTIFICATE_NAME` to `trove-main-tls-cert` in development, staging and production. Only `tlsrehearsal` uses `trove-rehearsal-tls-cert`.
Run steps 2 to 5 from `terraform/aws`.

```bash
kubectl delete certificate -n trove "${CERTIFICATE_NAME:?set the environment certificate name}"   # cert-manager removes the TXT record
kubectl delete service -n trove traefik   # the controller deletes the NLB and its security groups
kubectl delete pvc -n trove --all         # trove-ebs retains the volumes
aws ec2 describe-volumes --region "$(tofu output -raw region)" \
  --filters Name=tag:ebs.csi.aws.com/cluster,Values=true "Name=tag:Environment,Values=$ENVIRONMENT" \
  --query 'Volumes[].VolumeId' --output text
aws ec2 delete-volume --region "$(tofu output -raw region)" --volume-id VOLUME_ID   # for each approved volume ID
aws s3 rm "s3://$(tofu output -raw artifact_bucket)" --recursive
```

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

Verify the deletion inventory against the approved scope. After retiring dependent data, remove the platform inference credentials if the entire credential namespace is approved for deletion:

```bash
python3 ../../tools/remove_aws_platform_credentials.py --region "$(tofu output -raw region)" \
  --namespace "$(tofu output -raw inference_platform_namespace)" \
  --recovery-window-days "$(tofu output -raw secret_recovery_window_days)"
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
- The artifact, backup and recovery journal buckets while they hold objects, and retained Secrets Manager containers.

