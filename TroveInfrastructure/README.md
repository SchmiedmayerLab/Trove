<!--

This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

-->

# Infrastructure



The GitOps deployment layer: manages deployment of the [TroveServer](../TroveServer) and [TroveWeb](../TroveWeb) applications alongside supporting services (Keycloak, PostgreSQL, Traefik) across local and production environments, built with ArgoCD, Kustomize, Helm, and OpenTofu.

## Deployment Targets

- **Local development.** Start the backing services with [Docker Compose](docker/README.md) or run the full GitOps stack on [local Kubernetes](#local-kubernetes).
- **Google Cloud.** Use the [GKE deployment configuration](#google-kubernetes-engine) and the production `make prod-*` targets.
- **AWS.** Follow the [AWS deployment guide](AWS.md) to set up the account, create an EKS cluster with the [OpenTofu configuration](terraform/aws/) and run the production overlays on it.

## Prerequisites

Install via [Homebrew](https://brew.sh/) or your preferred package manager:

| Tool                                               | Install                       | Purpose                    |
| -------------------------------------------------- | ----------------------------- | -------------------------- |
| [kind](https://kind.sigs.k8s.io/)                  | `brew install kind`           | Local Kubernetes clusters  |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | `brew install kubernetes-cli` | Kubernetes CLI             |
| [helm](https://helm.sh/)                           | `brew install helm`           | Kubernetes package manager |
| [python3](https://www.python.org/)                 | `brew install python`         | Setup and test scripts     |
| [kubeconform](https://github.com/yannh/kubeconform) | `brew install kubeconform`    | Schema validation          |

## Quick Start

Production selects the production transport policy. Missing prerequisites stop
startup; there is no fallback to development mode.

Development and verification SeaweedFS instances use 32 volume slots and disable
anonymous telemetry. The explicit slot limit permits separate test collections;
the default allocation can exhaust available slots when two database test lanes
share one store. This is not additional disk capacity: existing data-volume and
container limits still apply. Production object storage needs its own provisioned
capacity and security acceptance.

Development uses one digest-pinned PostgreSQL/Timescale StatefulSet for the server,
plus the separate Keycloak database. Database and object-store data use retained volume
claims instead of ephemeral pod storage. These claims survive pod replacement, not
deletion of the namespace or KIND cluster; they are not backups or high availability.
Development schema changes require a fresh disposable database, not an in-place upgrade.

A separate [database operator Job](database-operator/README.md) initializes the schema
and provisions the restricted runtime and artifact cleanup logins. Serving pods receive no owner credential
and run no initializer. Docker, Kubernetes and recovery verification reuse the same
grant scripts. The production secret resources contain no seeded passwords: operators
must supply real values through Secret Manager before synchronization.

### Google Kubernetes Engine

Use the [OpenTofu configuration](terraform/gke/) for GKE and `make prod-bootstrap` on the intended GKE context.
The configuration keeps local state in `terraform/gke`; move an existing `terraform.tfstate` and `terraform.tfvars` from `terraform/` into that directory before running OpenTofu there.
New clusters use GKE Regular channel version `1.36.4-gke.1469000` or later and create the managed node pool directly.
Supply the production TLS Secret and the seven values named in [the Secret Manager inventory](terraform/gke/secrets.tf).
The External Secrets Operator's Google service account reads those seven secrets through Workload Identity.
The database operator Job needs `server-cleanup-db-credentials` for the artifact cleanup login; without it the Job fails and the server is not updated.
For an existing deployment, follow [the IAM adoption procedure](#gke-secret-access-adoption) before removing the legacy project grant.

The GKE site supplies S3-compatible artifact storage through the [GKE-only serving overlay](apps/gke/kustomization.yaml).
Set the HTTPS endpoint, bucket and region in [the GKE storage patch](apps/gke/storage.yaml).
Provision the `trove-artifact-storage` Secret in `trove` with keys `access-key` and `secret-key`, or set the references in that same patch to match your site Secret.
The patch gives the server and the artifact cleanup CronJob the same storage credentials.
Move any existing GKE storage settings from the shared production overlay into this patch before syncing.
Allow only the serving pods and the artifact cleanup pods (`app: trove-artifact-cleanup`) to reach the site's storage endpoint on TCP 443 and provide a bucket that supports the [artifact storage lifecycle](../TroveServer/README.md#artifact-storage).

#### GKE Secret Access Adoption

Use the existing deployment's OpenTofu backend, workspace and variables for both stages.
A new deployment can use the normal `make prod-plan` and `make prod-apply` sequence.

| Secret Manager name | ExternalSecret in namespace `trove` |
| --- | --- |
| `server-db-credentials` | `trove-postgres-credentials` |
| `server-runtime-db-credentials` | `trove-postgres-runtime-credentials` |
| `server-cleanup-db-credentials` | `trove-postgres-cleanup-credentials` |
| `keycloak-db-credentials` | `keycloak-db-secret`, `keycloak-postgres-credentials` |
| `keycloak-admin-credentials` | `keycloak-admin-secret` |
| `server-credentials` | `trove-server-secret` |
| `source-identity-keyring` | `trove-source-identity-keyring` |

For stage one, run the following from `TroveInfrastructure` in Bash with `gcloud`, `jq`, and the intended GKE context set in `GKE_CONTEXT`.
Inspect the saved plan before applying it and proceed only if the changes add the missing secret-level member grants and leave the existing project-level member in place.
Use the same Bash session for both stages to retain the plan directory and verification functions.

```bash
set -euo pipefail
: "${GKE_CONTEXT:?Set GKE_CONTEXT to the intended GKE context}"
plan_dir=$(mktemp -d)
trap 'rm -f "$plan_dir/secret-access.tfplan" "$plan_dir/remove-project-access.tfplan"; rmdir "$plan_dir"' EXIT
tofu -chdir=terraform/gke state show google_project_iam_member.external_secrets_accessor
tofu -chdir=terraform/gke plan \
  -target=google_secret_manager_secret_iam_member.external_secrets_accessor \
  -out="$plan_dir/secret-access.tfplan"
tofu -chdir=terraform/gke show "$plan_dir/secret-access.tfplan"
```

After reviewing the first plan, apply it and confirm the cluster's secret store uses the project and service account from OpenTofu.
Check that all seven secrets have the direct secret-level grant.

```bash
tofu -chdir=terraform/gke apply "$plan_dir/secret-access.tfplan"
project=$(tofu -chdir=terraform/gke output -raw project_id)
eso_account=$(tofu -chdir=terraform/gke output -raw secret_reader_identity)
store_project=$(kubectl --context "$GKE_CONTEXT" get clustersecretstore secret-store \
  -o 'jsonpath={.spec.provider.gcpsm.projectID}')
store_account=$(kubectl --context "$GKE_CONTEXT" -n external-secrets get serviceaccount external-secrets-sa \
  -o 'jsonpath={.metadata.annotations.iam\.gke\.io/gcp-service-account}')
test "$store_project" = "$project"
test "$store_account" = "$eso_account"

accessor_present() {
  jq --arg member "serviceAccount:$eso_account" \
    'any(.bindings[]?; .role == "roles/secretmanager.secretAccessor" and any(.members[]?; . == $member))'
}

for secret in server-db-credentials server-runtime-db-credentials server-cleanup-db-credentials keycloak-db-credentials \
              keycloak-admin-credentials server-credentials source-identity-keyring; do
  present=$(gcloud secrets get-iam-policy "$secret" --project="$project" --format=json | accessor_present)
  test "$present" = true
done
```

Verify that all eight ExternalSecrets can complete a fresh reconciliation before planning stage two.
This check reads only ExternalSecret status and requires a successful refresh strictly after the supplied cutoff.

```bash
verify_gke_refresh() {
  local cutoff=$1
  local -a eso_objects=(
    keycloak-admin-secret keycloak-db-secret keycloak-postgres-credentials
    trove-postgres-credentials trove-postgres-runtime-credentials trove-postgres-cleanup-credentials
    trove-server-secret trove-source-identity-keyring
  )
  local -a kubectl_gke=(kubectl --context "$GKE_CONTEXT" -n trove)
  "${kubectl_gke[@]}" annotate externalsecret "${eso_objects[@]}" "force-sync=$cutoff" --overwrite || return
  local attempt
  for ((attempt = 0; attempt < 24; attempt++)); do
    if "${kubectl_gke[@]}" get externalsecret "${eso_objects[@]}" -o json |
      jq -er --arg since "$cutoff" '
        select((.items | length) == 7 and all(.items[];
          .spec.secretStoreRef == {"kind": "ClusterSecretStore", "name": "secret-store"} and
          (.status.refreshTime // "") > $since and
          any(.status.conditions[]?; .type == "Ready" and .status == "True" and .reason == "SecretSynced"))) |
        .items[] | [.metadata.name, .status.refreshTime] | @tsv
      '; then
      return 0
    fi
    sleep 5
  done
  printf '%s\n' 'All eight ExternalSecrets must refresh successfully.' >&2
  return 1
}

verify_gke_refresh "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
tofu -chdir=terraform/gke plan -out="$plan_dir/remove-project-access.tfplan"
tofu -chdir=terraform/gke show "$plan_dir/remove-project-access.tfplan"
```

For stage two, apply only a reviewed plan that removes `google_project_iam_member.external_secrets_accessor` and retains all seven secret-level grants.
Verify the removed project binding for the same service account before triggering another reconciliation.
Record the post-removal cutoff and the eight resulting refresh timestamps as deployment evidence.

```bash
tofu -chdir=terraform/gke apply "$plan_dir/remove-project-access.tfplan"
present=$(gcloud projects get-iam-policy "$project" --format=json | accessor_present)
if [ "$present" != false ]; then
  printf '%s\n' 'The project-level Secret Manager grant is still present.' >&2
  exit 1
fi
cutoff=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf 'Post-removal cutoff: %s\n' "$cutoff"
verify_gke_refresh "$cutoff"
```

Use a clock synchronized to UTC and allow time for Google IAM changes to propagate.
To check the effective access boundary after IAM propagation, use [Policy Troubleshooter](https://docs.cloud.google.com/policy-intelligence/docs/troubleshoot-access) to confirm that this service account lacks `secretmanager.versions.access` on an unrelated synthetic secret, including through inherited roles.

### Source Identity Encryption Keys

The serving deployment mounts `trove-source-identity-keyring` read-only with mode
0440 and group 999. Only the server receives this file; database operator and web
pods do not. External Secrets reads the complete version-1 keyring JSON from
`source-identity-keyring` in the configured secret store. Production Terraform
creates the secret container without generating or retaining its value in state.
Provision the value before synchronization using the server's
`create-source-keyring --output <absolute-new-file>` command and your secret-store
upload workflow. Never commit or include the resulting file in verification artifacts.

Retain encryption keys and their IDs through server replacement and rotation.
Adding a current encryption key must preserve keys needed by retained envelopes;
restart serving processes after updating the secret. Back up the secret separately
with the database and exercise restoration before using real participant data.
Participant identity keys remain unchanged when their storage encryption is rotated.

The disposable development Vault setup creates a random keyring using create-only
compare-and-set. It cannot overwrite an existing value. Development Vault itself is
in-memory: losing it loses this keyring unless separately backed up. Restoring a
retained database requires restoring the corresponding keyring; reseeding Vault is
not identity recovery. Production never uses this development seeder.

### Production Database

Production uses CloudNativePG 1.30.1 (chart 0.29.1), PostgreSQL 18.7 and TimescaleDB
2.32.3, with immutable multi-architecture image references. Its supported
[image-volume extension mechanism](https://cloudnative-pg.io/docs/1.30/imagevolume_extensions/)
requires Kubernetes 1.35 or later and a compatible runtime (containerd 2.1+ or
CRI-O 1.31+). Confirm ImageVolume support before bootstrap. The PostgreSQL and
extension images both target PostgreSQL 18 on Debian Trixie; do not mix their OS,
major version or architecture. The pinned extension image is built from the
TimescaleDB packages for PostgreSQL 18.7, the server version that Keycloak's
database, without an extension, also uses.

The Cluster preloads TimescaleDB and disables its telemetry. The `Database/trove`
resource installs the extension at the pinned SQL version. On first installation,
wait for the Cluster to become Ready and the Database's `status.applied` to be true
before running the schema Job. The server verifies these prerequisites and fails
closed if they are missing. These are fresh-database definitions, not in-place
upgrades.

The extension image, `ghcr.io/schmiedmayerlab/trove-timescaledb-oss`, contains the
Apache-2 edition and is built from [its recipe](timescaledb-extension/README.md). The Docker Compose stack, the development cluster, the schema
Job, the restart verifier and the PostgreSQL test job use the matching Apache-2
image `timescale/timescaledb:2.32.3-pg18-oss`, so every environment runs the same
edition. The Apache-2 edition supports the receiver and basic hypertables; it does
not provide the additional Timescale-licensed features, such as compression, that
the benchmark uses. The benchmark therefore runs the community edition and is not
production-capacity evidence. Clinical facts are stored in ordinary indexed tables
without partitioning or compression.

The schema owner receives only `CREATEROLE` and `pg_read_all_settings` in addition
to database ownership, through two fixed bootstrap statements. Its Secret username
must match the configured owner, `trove`. Do not also place this owner in CNPG's
`managed.roles`: its membership reconciliation can remove the administration grant
needed by the shared runtime-provisioning script. See
[operator privileges and lifecycle](database-operator/README.md).

### Local Network-Policy Verification

The local KIND configuration pins Kubernetes 1.35.8, matching the database
extension baseline. Its default networking includes NetworkPolicy support; no
additional CNI installation is needed for this bounded check.

The development bootstrap discovers the single KIND API endpoint and passes its
exact IPv4 `/32` into ArgoCD's infrastructure parameters. CNPG and Traefik can reach
only that address on TCP 6443 and the pinned Kubernetes Service address on TCP 443;
application pods retain default-deny egress. This accounts for Service destination
translation without allowing the whole Docker network. Production keeps its own
control-plane policy. The infrastructure Application uses server-side dry-run
comparison so Kubernetes-defaulted PVC template fields do not cause permanent
`OutOfSync` status; no desired fields are excluded from comparison.

```sh
python3 -B tools/verify_network_policy.py \
  --kind /absolute/path/to/kind \
  --probe-image trove-fhir-validator:local-warm
```

Run from `TroveInfrastructure` with its tooling requirements installed, Docker,
kubectl and a local image containing `python3`. The example reuses the validator
image, but overrides its command with synthetic TCP listeners and supplies no
validator assets, participant data or application credentials.

The verifier owns a randomly named two-node cluster and explicit kubeconfig;
it never uses the current kubectl context. It checks listener reachability before
applying the rendered AWS policies, which extend the production policies, then requires two passing matrices of
allowed and denied connections through both pod and Service addresses, including
the dashboard's port-80-to-8080 translation. Cases include database separation,
dashboard isolation, rejected plaintext identity routing, validator isolation and
matching labels from another namespace. Fresh connections prevent existing sessions from hiding policy
changes. The cluster is removed on success or failure and results remain locally.

This verifies the local policy implementation and selected pod/Service paths, not
GKE Dataplane V2, external identity/API routes, DNS, TLS or the full application
deployment. Production acceptance must verify those boundaries
in the target environment as well.

### Production Transport

The production manifests require certificates; they do not provision a new private
certificate authority or fall back to plaintext when trust is unavailable:

- The server and database operator mount only `ca.crt` from CloudNativePG's
  `trove-db-ca` Secret. Keycloak mounts only `ca.crt` from `keycloak-db-ca`.
  CA signing keys must never be projected into application pods. Swift clients and
  the grant process verify the database hostname as well as its certificate chain.
- Keycloak exposes HTTPS on port 8443; the API and dashboard use port 8080, using the existing `trove-main-tls-secret` certificate for the platform hostname (`console.troveplatform.org` in the GKE overlay).
  Traefik verifies that same identity on all three backend connections through one `platform-https` transport.
  Sharing this certificate avoids a second PKI, but gives ingress, Keycloak, API and dashboard access to its private key; restrict Secret access accordingly.
  The database operator never receives the serving key.
  The dashboard's ClusterIP Service still uses port 80; its connection to the container is HTTPS on port 8080, not plaintext HTTP.
- On AWS, a private CA in the `trove` namespace signs the FHIR validator's certificate, and an init container joins its certificate with `trove-db-ca`'s `ca.crt` into the server's trust file at pod start.
  The file changes only when the pod is recreated; see [AWS.md](AWS.md#fhir-validator-and-document-extractor).
- The server and realm importer use the site's HTTPS `/auth` URL with certificate verification enabled.
  Their identity egress is restricted to the configured load-balancer addresses on port 443.
  Update those addresses together with the Traefik service configuration.
  Do not broaden egress to compensate for a failed route.

Before enabling production synchronization, provision the public certificate Secret
and its renewal mechanism. The retained cert-manager issuer and Certificate resources
are not included in the overlay until DNS/issuance are configured. Missing Secrets
prevent pod startup. Projected mounts receive Secret updates, but existing client trust
contexts may not: roll the server and Keycloak after database CA rotation, and rerun
the operator with the updated trust. Verify public certificate reload and overlapping
trust during rotation before relying on unattended renewal.

For routine public-certificate renewal, publish a valid replacement before expiry
and verify its new serial through a fresh, fully verified connection to both ingress
and Keycloak. Traefik serves the renewed certificate at once. The kubelet updates the
mounted files within about a minute; the API and dashboard check them once a minute and
Keycloak once an hour, so each uses the renewed identity for new connections within about
two minutes, or an hour for Keycloak, without a restart; verify a fresh backend connection.
The API and dashboard do not check expiry: Traefik's backend verification rejects an
expired replacement. Local service tests verify reload and rejection of expired
replacements, but not Kubernetes Secret renewal. Replacing a certificate does not revoke already-established TLS sessions:
for a compromised key or withdrawn CA, drain/restart affected clients and servers
as part of the incident procedure, then verify rejection using fresh connections.
Do not use an existing keep-alive connection or an HTTPS readiness probe as evidence
that a new certificate is trusted.

Deployment acceptance must test the actual cluster's load-balancer return path, DNS,
network-policy enforcement, invalid/expired/wrong-host certificates, and certificate
rotation. Kubernetes HTTPS readiness probes do not establish certificate trust.
Rendered manifest tests verify configuration relationships, not these runtime guarantees.
The API and dashboard routes require HTTPS without a verification bypass. Their rendered
configuration and local tests do not replace actual cluster routing/renewal acceptance.

Ingress access logs retain only timestamp, method, status, duration and configured
route/service names. Headers, URLs, query strings and client addresses are excluded in
both environments. These operational logs are not the study audit trail; do not add
participant identifiers or credential-bearing URLs to routing names or diagnostics.
The dashboard disables Nginx access and request-error logs; startup diagnostics
remain available. Do not enable its default URL-bearing logs in production.
The production server sets `LOG_LEVEL=warning` so Vapor's default informational
request-path logs do not record source/enrollment identifiers. This does not disable
the transactional study audit trail. Do not enable verbose application or database
logging against real participant data; reproduce with synthetic fixtures instead.

### Realm Import

The `keycloak-config-cli` Job imports two realms after each synchronization, and applies each when its content after substitution changed:

- [`trove`](infrastructure/base/keycloak/realm/participant-realm.json) for participants: the participant app `trove-app`, registration, password reset and local accounts.
- [`trove-researchers`](infrastructure/base/keycloak/realm/researcher-realm.json) for researchers and platform administrators: the dashboard `trove-web`, `trove-cli`, `trove-draft-editor`, Argo CD and the server's own client `trove-server`, without registration or password reset.

An account exists in one realm only, so the same email address can belong to a participant account and a researcher account.
The researcher realm owns its identity providers and top-level authentication flows: an import that applies the realm removes those created in the Keycloak console.
The import keeps top-level groups that the realms do not define (`IMPORT_MANAGED_GROUP=no-delete`), such as groups an operator creates; subgroups of a group that a realm defines follow the import.
Without identity provider settings, it has none and holds local accounts that an operator creates; on AWS, [Identity Provider](AWS.md#identity-provider) describes the settings.
The development and Compose stacks hold local fixture accounts in both realms.

[`tools/verify_keycloak_realm.py`](tools/verify_keycloak_realm.py) imports both realms into a disposable Keycloak with the pinned `keycloak-config-cli`, first without and then with the identity provider settings of the [module's tests](terraform/modules/identity-provider/tests/identity-provider-settings.json), and a second Keycloak as the provider.
It checks that the researcher clients and the account console send the sign-in to the provider without a password form.
It checks that an identity listed in `administrators` receives `trove-platform-admin`, that an unlisted one does not, and that every researcher account comes from the provider.
Its provider releases names for some accounts and `email_verified` for one account only, as false: two of the accounts without names each sign in twice without a verification step, with the identity claim as username and a verified email address unless the provider states otherwise, and the account API refuses a username change.
Between the two sign-ins, the provider renames one of them in mixed case, and the same account, with the same link to the provider, then has the new name in lowercase as username and in its token.
An account with a stored verification action signs in without a verification step, and the first sign-in of an account for which the provider releases no identity claim fails in the researcher realm and creates no account.
When the provider stops releasing the claim of an existing account, its next sign-in keeps the account and its link with an empty username, and the sign-in after the provider releases the claim again sets the username again.
Researcher tokens carry the username claim, `email_verified` and the names that the provider released.
It checks that a first sign-in fails and links nothing when a researcher account has the same username or email address, and that the next sign-in removes `trove-platform-admin` from an unlisted identity when an operator granted it.
No researcher client issues an offline token, account linking is disabled, and the account API refuses an email change.
It checks the participant app's password sign-in and registration in the participant realm, with a token that holds only `trove-participant`.
Both tokens carry the audience, subject and email claims and the client that the server reads, and the dashboard token carries its session.
With the provider, the researcher realm refuses registration, password reset and the password grant of `admin-cli`, and no required action sets a password.
A session of a local account from before the provider continues until the account is deleted, and a group created outside the import stays.
An import without the settings removes the provider and its sign-in flow and restores the built-in browser flow, and an import creates the researcher realm with the provider in one run.
The infrastructure workflow runs it; locally it needs Docker and Python 3.
It also checks that Keycloak reads the mounted theme, that both realms name it and that their sign-in pages use its stylesheets.
A mail catcher receives a password reset email of the participant realm, whose HTML part has the Trove layout and whose plain text part has the same link.

### Sign-In Theme

Both realms show their sign-in pages and send their emails with the theme `trove` in [`infrastructure/base/keycloak/theme`](infrastructure/base/keycloak/theme); the account console keeps Keycloak's own theme.
The theme extends Keycloak's `base` theme: its layout, the sign-in form, the expired page and the English texts replace those of `base`, and every other page keeps the template of `base` within the Trove layout.
Pages follow the system's light or dark appearance and print in the light palette.

The upstream Keycloak image reads the theme from `/opt/keycloak/themes/trove`.
Kubernetes mounts it read-only from the ConfigMap `keycloak-theme`, which [`kustomization.yaml`](infrastructure/base/keycloak/kustomization.yaml) generates with a hash of the content in its name, so a changed theme starts new Keycloak pods; Keycloak caches themes until it restarts.
The Compose stack mounts the same folder.
A new file in the theme needs an entry in the ConfigMap generator and in the volume's `items` of [`keycloak.yaml`](infrastructure/base/keycloak/keycloak.yaml).

The pages use the class names of the dashboard's Grove components and its Tailwind utilities.
[`TroveWeb/scripts/keycloak-theme.ts`](../TroveWeb/scripts/keycloak-theme.ts) writes the class names into the login theme's `theme.properties` and compiles its stylesheet `trove.css` from [`keycloak-theme.css`](../TroveWeb/src/styles/keycloak-theme.css) with the dashboard's Tailwind configuration and colors.
After a change to the dashboard's colors, Tailwind, Grove or the theme's templates, run `npm run build:keycloak-theme` in `TroveWeb`; the web checks fail while the committed files differ from its output.
[`tools/keycloak_theme.py`](tools/keycloak_theme.py) writes the emails' colors to `palette.ftl` from the dashboard's [`color.css`](../TroveWeb/src/styles/color.css), as hexadecimal values for email clients; the tooling tests fail while it is stale.

### Identity Provider

Researchers can sign in through one OpenID Connect identity provider instead of local accounts.
The OpenTofu module [`terraform/modules/identity-provider`](terraform/modules/identity-provider) validates the provider's settings and renders them as the environment of the realm import.
Every deployment applies the same three parts: the [identity provider component](infrastructure/components/identity-provider), the rendered settings as the data of its ConfigMap `keycloak-identity-provider`, and the client secret under the key `clientSecret` of the secret `identity-provider-credentials` in the deployment's secret store.
Registration at the provider, the settings and the claim that names an account are described under [Identity Provider](AWS.md#identity-provider) in the AWS guide; they are the same for every deployment.

- AWS: the variable `identity_provider` of [`terraform/aws-cluster`](terraform/aws-cluster) adds the component and the settings through the site values, and [`terraform/aws`](terraform/aws) creates the secret.
- GKE: [`terraform/gke`](terraform/gke) creates the secret in Secret Manager. With its variable `identity_provider` it outputs `identity_provider_settings` and `identity_provider_server_settings`. Add `../components/identity-provider` under `components` of [`infrastructure/prod`](infrastructure/prod), patch the data of the ConfigMap `keycloak-identity-provider` with `tofu output -json identity_provider_settings`, and add `identity_provider_server_settings` to `trove-server-config` in [`apps/prod`](apps/prod). With its variable `initial_teams` it outputs `initial_teams_server_settings`, which also goes into `trove-server-config`.
- Local: the development cluster and the Compose stack import researcher realms with fixture accounts that read no provider settings. [`tools/verify_keycloak_realm.py`](tools/verify_keycloak_realm.py) imports the base realms with the module's test settings into a local Keycloak, with a second Keycloak as the provider.

### Inference Provider

A deployment can give its initial teams an OpenAI-compatible inference provider for hosted authoring.
The OpenTofu module [`terraform/modules/inference-provider`](terraform/modules/inference-provider) validates the provider's settings and renders the route file and the daily allowance, which bind the initial teams and the deployment's platform credential vault.
Every deployment applies the same parts: the [inference provider component](apps/components/inference-provider), the rendered settings as the data of its ConfigMap `trove-inference-provider`, the keyring under `inference-keyring` and the provider's key under `inference-provider-key` in the deployment's secret store.
The database operator's `provision-inference` step registers the route and imports the key into the vault, as the [server](../TroveServer/README.md#inference-provider) describes.
The settings and the key are described under [Inference Provider](AWS.md#inference-provider) in the AWS guide.

- AWS: the variable `inference_provider` of [`terraform/aws-cluster`](terraform/aws-cluster) adds the component and the settings through the site values, and [`terraform/aws`](terraform/aws) creates the secrets, the operator role and the server's access to the vault.
- GKE: [`terraform/gke`](terraform/gke) creates `inference-keyring`, `inference-provider-key` and the vault secret `trove-inference-platform` in Secret Manager, and grants the Kubernetes service accounts `trove-server` and `trove-database-operator` access through Workload Identity Federation. With its variable `inference_provider` it outputs `inference_provider_settings` and `inference_provider_egress`. Add `../components/inference-provider` under `components` of [`apps/prod`](apps/prod), patch the data of the ConfigMap `trove-inference-provider` with `tofu output -json inference_provider_settings` and the egress of the NetworkPolicy `allow-server-to-inference-provider-egress` with the peers and port of `inference_provider_egress`, and replace the AWS addresses and annotations of the component with the Google API and metadata server access of the site. Write a 32-byte keyring in the format of the source identity keyring to `inference-keyring` and the provider's key to `inference-provider-key`.
- Local: the Compose stack and the development cluster have no inference provider, because platform credentials need AWS Secrets Manager or Google Secret Manager with a workload identity.

### Directory Lookup

The invitation form can complete and check identities in the institution's LDAP directory, as the [server](../TroveServer/README.md#directory-lookup) describes.
The OpenTofu module [`terraform/modules/directory`](terraform/modules/directory) validates the directory's settings and renders the `DIRECTORY_*` values of `trove-server-config`.
Every deployment applies the same three parts: the [directory component](infrastructure/components/directory), the rendered values in `trove-server-config`, and the bind password under the key `password` of the secret `directory-credentials` in the deployment's secret store.
The component maps the secret to `trove-directory-credentials`, which the server mounts at `/run/secrets/directory/password`, and admits the server to public addresses on the directory's port.
The settings, the password and what a deployment needs from its institution are described under [Directory Lookup](AWS.md#directory-lookup) in the AWS guide; they are the same for every deployment.

- AWS: the variable `directory` of [`terraform/aws-cluster`](terraform/aws-cluster) adds the component, the values and the port through the site values, and [`terraform/aws`](terraform/aws) creates the secret.
- GKE: [`terraform/gke`](terraform/gke) creates the secret in Secret Manager. With its variable `directory` it outputs `directory_server_settings` and `directory_port`. Add `../components/directory` under `components` of [`infrastructure/prod`](infrastructure/prod), add `directory_server_settings` to `trove-server-config` in [`apps/prod`](apps/prod), and patch the port of the NetworkPolicy `allow-server-to-directory-egress` when it is not 636.
- Local: [`docker/directory.yml`](docker/directory.yml) adds the values and the password file to the Compose stack.

### Local Kubernetes

Dev bootstrap configures the kind nodes to pull Docker Hub images by digest from `mirror.gcr.io`, with Docker Hub as the fallback.

#### Existing Kind Clusters

The kind configuration binds the Kubernetes API and both ingress ports to `127.0.0.1`.
Run `docker port trove-control-plane` to inspect the API mapping on `6443/tcp` and ingress mappings on `30080/tcp` and `30443/tcp`.
Each mapping should report `127.0.0.1` on the host, with ports 80 and 443 for ingress.
Kind applies these mappings when it creates the cluster.
Dev bootstrap checks that the current kubeconfig selects a matching kind context and cluster, and that its API endpoint matches the address and port Docker publishes for `6443/tcp`.
It requires both ingress mappings and refuses to bootstrap if any API or ingress binding uses a non-loopback address.
The refusal preserves the cluster and its data.
Back up any local data you need before running `make dev-down` from `TroveInfrastructure`, which removes the cluster and its cluster-local data.
Then run `make dev` to create a fresh cluster with the current configuration.

#### Exact-Revision Local Stack

From a clean repository checkout of a commit Argo CD can fetch, run this sequence from the repository root with Docker, kind and Helm available.
It uses the two Docker build and load commands from [the infrastructure workflow](../.github/workflows/infrastructure.yml).
The fresh cluster starts with neither Trove image cached, and loading both locally built images before bootstrap gives the dev overlay's `:main` tags the same source revision as the manifests.

```bash
(
  set -euo pipefail
  changes=$(git status --porcelain)
  test -z "$changes"
  revision=$(git rev-parse --verify HEAD)
  clusters=$(kind get clusters)
  if grep -Fxq trove <<<"$clusters"; then
    printf '%s\n' 'Use a fresh trove cluster for an exact-revision run.' >&2
    exit 1
  fi

  kubeconfig=$(mktemp)
  trap 'rm -f "$kubeconfig"' EXIT
  kind create cluster --name trove --config TroveInfrastructure/tools/kind-config.yaml --kubeconfig "$kubeconfig"
  docker build -f TroveServer/Dockerfile -t ghcr.io/schmiedmayerlab/trove-server:main .
  docker build -f TroveWeb/Dockerfile -t ghcr.io/schmiedmayerlab/trove-web:main .
  kind load docker-image --name trove ghcr.io/schmiedmayerlab/trove-server:main
  kind load docker-image --name trove ghcr.io/schmiedmayerlab/trove-web:main
  KUBECONFIG="$kubeconfig" python3 TroveInfrastructure/tools/setup.py --revision "$revision"
  make -C TroveInfrastructure test
)
```

Open the dashboard at `https://localhost/` and Argo CD at `https://localhost/argo` once the applications sync.
From `TroveInfrastructure`, run `make dev-status` for sync status and `make test` for the smoke test, both with a temporary kubeconfig for the `trove` cluster.

For routine development, `make dev` creates or reuses the cluster and installs Argo CD using a temporary kubeconfig.
A reused cluster can retain a previous `:main` image in its cache.
Use `make dev BRANCH=my-feature` to track a remote manifests branch.
Use the exact-revision procedure when the server or dashboard must match that branch's code.
For unpushed application code, build and run the local images with [Docker Compose](docker/README.md).

### Dev Test Users

All dev users share the password `password123`. Researchers sign in to the realm `trove-researchers`, participants to the realm `trove`.
Before the server starts, its development-only command `seed-team-membership` adds `leland@example.com` and `jane@example.com` to the team "Schmiedmayer Lab" in the server's database.
`admin@example.com` holds the realm role `trove-platform-admin` and belongs to no team.

| Username             | Realm               | Role                                      |
| -------------------- | ------------------- | ----------------------------------------- |
| `admin@example.com`  | `trove-researchers` | Platform administrator                    |
| `leland@example.com` | `trove-researchers` | Team administrator, Argo CD administrator |
| `jane@example.com`   | `trove-researchers` | Team researcher                           |
| `alice@example.com`  | `trove`             | Participant                               |

## Docker Development

For running backing services (PostgreSQL, Keycloak) without Kubernetes, see the [Docker setup guide](docker/README.md). This is the recommended approach when developing the [TroveServer](../TroveServer) or [TroveWeb](../TroveWeb) applications locally.
