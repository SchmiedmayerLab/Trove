<!--
This source file is part of the Trove open-source project
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# AWS Deployment

Trove runs on an existing Amazon EKS cluster.
The AWS overlays reuse the production Traefik routes, database and schema provisioning, Keycloak, and application TLS.
The deployment uses a public TCP Network Load Balancer (NLB), Amazon EBS for the two databases, AWS Secrets Manager for bootstrap secrets, and Amazon S3 for artifacts.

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
Cluster creation, backups, high availability and egress for additional integrations require site configuration.
Local renders establish configuration shape.
EKS reconciliation, TLS, workload identity and data operations require verification on the target cluster.
