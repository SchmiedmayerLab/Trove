<!--
This source file is part of the Trove open-source project
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# AWS Deployment

Trove runs on an Amazon EKS cluster in a dedicated AWS account.
The AWS overlays reuse the production Traefik routes, database and schema provisioning, Keycloak, and application TLS.
The deployment uses a public TCP Network Load Balancer (NLB), Amazon EBS for the two databases, AWS Secrets Manager for bootstrap secrets, and Amazon S3 for artifacts.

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
OpenTofu creates the deploy function with the provisioning role.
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
Update the DNS record and site values to the new addresses.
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

### Removal

1. Destroy the deployment with OpenTofu. Resources and roles it created are not part of the stack.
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

## Cluster and Network

- Use a dedicated IPv4 EKS cluster with Linux EC2 nodes, Kubernetes 1.35 or later, and an ImageVolume-capable runtime.
  Use the private EKS API endpoint and restrict pod access to EC2 instance metadata. [CloudNativePG ImageVolume requirements](https://cloudnative-pg.io/docs/1.30/imagevolume_extensions/).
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
| `system:serviceaccount:trove:trove-server` | `s3:ListBucket` (for HeadBucket) and `s3:GetBucketVersioning` on `arn:aws:s3:::BUCKET`. Grant `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` on `arn:aws:s3:::BUCKET/*`. |
| `system:serviceaccount:external-secrets:external-secrets-sa` | `secretsmanager:GetSecretValue` on the exact AWS Secrets Manager secret ARNs for this deployment. A customer-managed Secrets Manager key also requires `kms:Decrypt` on that key. |

Create a dedicated, same-region, general-purpose S3 bucket with a dot-free name, Block Public Access and default encryption.
SSE-S3 works with the permissions above.
Keep the bucket unversioned from creation.
In AWS web identity mode, Trove checks bucket existence and versioning at serving startup and checks versioning before every upload.
Enabled or suspended versioning, a missing bucket, or a failed status check prevents startup.
The S3 provider also checks versioning before each artifact deletion in both credential modes.
The versioning check and the object operation use separate S3 requests, so versioning can change between them.
Use IAM to restrict `s3:PutBucketVersioning` to designated bucket administrators and keep versioning disabled for this bucket.
See [S3 permissions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_s3.html), [HeadBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadBucket.html), [S3 Versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html), and [Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html).

Set `S3_AUTH_MODE=aws-web-identity`, `S3_BUCKET`, and `S3_REGION` through the AWS application overlay.
The IRSA webhook supplies `AWS_ROLE_ARN` and the projected file identified by `AWS_WEB_IDENTITY_TOKEN_FILE`.
Leave `S3_ENDPOINT`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `AWS_ENDPOINT_URL`, `AWS_ENDPOINT_URL_STS` and `AWS_ENDPOINT_URL_S3` unset.

Provision these Secrets Manager names in the same AWS region before synchronization.
The shared ExternalSecret definitions map them to Kubernetes Secrets.

| Secret name | Value |
| --- | --- |
| `server-db-credentials` | JSON with `username` set to `trove` and a `password`. |
| `server-runtime-db-credentials` | JSON with a restricted runtime `username` distinct from `trove`, and a `password`. |
| `keycloak-db-credentials` | JSON with `username` set to `keycloak` and a `password`. |
| `keycloak-admin-credentials` | JSON with `username` and `password`. |
| `server-credentials` | JSON with `KEYCLOAK_CLIENT_SECRET`. |
| `source-identity-keyring` | Complete keyring JSON. See [Source Identity Encryption Keys](README.md#source-identity-encryption-keys). |

Create the `trove` namespace and provision its `trove-main-tls-secret` TLS Secret with the trusted certificate chain and key for the chosen hostname.
Plan external issuance and renewal before starting sync.
See [Production Transport](README.md#production-transport) for the shared trust and renewal behavior.

## Site Configuration

Set the site values in the AWS files before rendering or synchronizing.

| File | Values |
| --- | --- |
| [Application overlay](apps/aws/kustomization.yaml) | Site hostname in the server and web URLs and `TROVE_STUDY_CANONICAL_BASE`, published server and web image digests, server IRSA role ARN, bucket name and bucket region. |
| [Infrastructure overlay](infrastructure/aws/kustomization.yaml) | Same site hostname in the route matches, Traefik backend identity, and Keycloak and realm import URLs. |
| [Secret store patch](infrastructure/aws/secret-store.yaml) | Secrets Manager region. |
| [AWS External Secrets Helm values](argocd-apps/aws/kustomization.yaml) | Reader IRSA role ARN in the controller's ServiceAccount annotation. |
| [Network policy patches](infrastructure/aws/network.yaml) | Kubernetes Service IP and reachable private EKS API IPs on both control-plane allowlists. Set both identity-client allowlists to the NLB's Elastic IPs. |
| [S3 and STS network policy](infrastructure/aws/server-aws-egress.yaml) | Private IPs returned by DNS for the regional S3 and STS interface endpoints. Keep the policy limited to the serving pods and TCP 443. |
| [Traefik values](argocd-apps/aws/traefik-values.yaml) | Public subnet IDs and matching Elastic IP allocation IDs in the same order. |
| [Root Application](argocd-apps/aws/root-app.yaml) and [child overlay](argocd-apps/aws/kustomization.yaml) | Replace every `DEPLOYMENT_REVISION` with the same protected release tag for the site configuration. For a deployment fork containing these manifests, use its repository URL in the root and both child source patches. |

From `TroveInfrastructure`, run `make validate` for local Kustomize renders.
Render Traefik with the pinned chart from the [base Application](argocd-apps/base/traefik.yaml) using the production values followed by the AWS values.

Install Argo CD in the `argocd` namespace with the chart version pinned in [the bootstrap script](tools/setup.py), the [shared bootstrap values](bootstrap/helm-values/base.yaml) and then the [AWS bootstrap values](bootstrap/helm-values/aws.yaml).
Give Argo CD read access to the deployment revision and Helm chart repositories.
On the explicit EKS context, apply the configured [root Application](argocd-apps/aws/root-app.yaml) and sync `root-aws`.
The AWS bootstrap health check waits for CloudNativePG to apply the database extension before the schema Job runs.
Access Argo CD through your cluster's management interface at `/argo`.

## Deployment Verification

With access to impersonate service accounts on the intended EKS context, check the controller's effective TokenRequest permission.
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

On the target cluster, verify NetworkPolicy enforcement and the NLB return path, both database claims, the Timescale extension, the realm import, and the three TLS routes.
Use a synthetic artifact to verify native S3 startup, upload, download and deletion, including after credential refresh.
Verify certificate renewal and restoration of the databases, retained artifacts and matching encryption keys before using study data.
Use an AWS account that is approved for the data it will hold.
Cluster creation, backups, high availability and egress for additional integrations require site configuration.
Local renders establish configuration shape.
EKS reconciliation, TLS, workload identity and data operations require verification on the target cluster.
