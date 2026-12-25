<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# Server

The Vapor backend: a REST API for studies, components, schedules, and enrollments. It conforms to the generated `APIProtocol` from [`TroveAPI/`](../TroveAPI), takes its study configuration types from `GroveStudyDefinition`, and exposes Grove's module system to route handlers through the local `GroveVapor` target.

Provider account connections are available only when a deployment sets both
`PROVIDER_CONFIGURATION_FILE` and `PROVIDER_SECRETS_FILE`; without them, participant linking
is unavailable. For approved account integrations, configuration and durable collection
behavior, see [Provider collection](../docs/Provider-Collection.md).

## Getting started

Use the single [local infrastructure setup](../TroveInfrastructure/docker/README.md)
for database initialization and runtime grants. Schema changes require a fresh
development database, not a data migration. There is no separate server-only Compose file.

For native development, copy `.env.example` to `.env` in `TroveServer/`, configure the
same restricted runtime login, and run from that directory after the backing services
and operator setup have completed:

```bash
swift run TroveServer serve
```

Container builds use the pinned Swift 6.4 Ubuntu toolchain and a separate, digest-pinned
Wolfi runtime with glibc, the binary's dynamic libraries, certificate roots and time-zone
data. The server runs as UID/GID 999, matching the Kubernetes security context. Both
architectures must pass the exact-image vulnerability scan and real-store checks;
changing the runtime does not waive findings or change the compiler toolchain.

Container builds take the full lowercase commit hash as the `SOURCE_REVISION` build argument.
It sets the image's `org.opencontainers.image.revision` label and the revision that
`GET /api/v0/revision` returns without authentication as `{"revision": "<commit>"}`.
Deployment configuration cannot change it. A build without it, such as a local build,
answers `503` with the problem title `Source Revision Unavailable`. A malformed value fails the build.

## Commands

Serving, artifact cleanup and `reverse-retraction` use restricted credentials. Schema creation uses a
separate operator login; never copy that login into the serving environment. Startup
rejects database owners, elevated roles and permissions to mutate audit, published
study, accepted consent, clinical event, recording transfer, data-grant or append-only provider history. Source records permit only their one-way revocation
update; their ownership and identity remain fixed. Installing Timescale and granting privileges are operator responsibilities,
not actions the application performs while serving.

The `migrate --yes` command creates the current schema and Fluent history in one
PostgreSQL transaction. A transaction-scoped advisory lock rejects competing operators;
retry after the active operator finishes. Initialization has a two-minute transaction
deadline, a one-minute statement deadline and a 15-second database-lock deadline.
Failure rolls back both schema changes and history; losing the connection releases
the initialization lock. Serving never initializes the schema.

This command is not an upgrade path or a schema-equivalence check for older development
versions. Recreate an identified disposable database when the schema changes;
`--revert` is unsupported. Audit history remains append-only within a database's lifetime.

The `provision-inference` command applies the deployment's
[inference provider](#inference-provider) with the operator login after `migrate --yes`.
It creates the initial teams first, so a deployment's operator step does it before the server
starts.

The `restore reconcile` command prepares a new or restored database for service. It runs with the
operator login after `migrate --yes`, while the server and the artifact cleanup are stopped, and requires
`TROVE_DATABASE_GENERATION`. In one transaction it cancels every authoring job that is not applied and
erases its document, with one audit event per job; settles every open inference reservation as uncertain,
which charges it like an open one; and stores the configured generation in `database_generation` with one
`restore.reconciled` audit event that names the generation and both counts. With `--operator` and `--records`
this event also names, as its initiator, the AWS role session that ran the recovery or reset, and the SHA-256
digests of the operator's records. The [recovery tool](../TroveInfrastructure/AWS.md#archive-generations) passes
both. Pass both or neither; without them the event names only the command. It changes nothing when the
database already holds that generation. Otherwise it refuses to run while the serving or the cleanup login
is connected to the database. Its last line names the generation and both counts.

When the connection drops or the server stops during an authoring request or a connection check, its
outcome is unknown. Its full reservation counts against the daily token allowance on the UTC day of the
reservation, and also on the next day when it was reserved in the last hour of the day. An unknown
connection check blocks further checks of its allowance for ten minutes. Many dropped requests can still
use up one day's allowance.

`TROVE_DATABASE_GENERATION` is a lowercase UUID that names the data the deployment serves. With it, the
server and `cleanup-artifacts` refuse to start on a database that holds another generation or none, and
`GET /api/v0/health/ready` answers `503` in that case or while the database does not answer within two
seconds. Requests share one such read, and the server reuses its answer for five seconds. Without
the variable the check is off; every command that uses the database refuses an empty, malformed or all-zero
value. `GET /api/v0/health` reports only that the process serves.

The check runs only at start and in the readiness route. A server that keeps running while its database is
restored by other means answers `503` there, but its background workers continue. Stop the server and the
artifact cleanup before any restore. The check does not detect a restore that keeps the configured
generation.

The `seed-team-membership` command exists only when `APP_ENVIRONMENT` is `development`. It gives an enabled
account of the researcher realm a membership with
`--team <name> --account <user name> --role admin|researcher` and creates the team when no team has
that name. With `--study <id> --grants data-reader,data-exporter,audit-reader,study-editor,principal-investigator` it
also grants access to a study of that team. It adds only what is missing: it does not change the role of an
active membership, and it does not add a member again whose membership was removed. It records each change in
the audit history with the system actor `urn:trove:system` and subject `development-seed`. It runs with the
serving database credentials and looks the account up with the server's Keycloak client.

The `cleanup-artifacts` command deletes expired unaccepted artifacts, the objects of abandoned export attempts and
unreachable derived artifacts, described under [Artifact storage](#artifact-storage). Each run handles at most 100
artifacts and 100 export attempts; `--limit` lowers both. It uses the server's database and object storage settings
with a separate cleanup login, which the [database operator](../TroveInfrastructure/database-operator/README.md#artifact-cleanup)
provisions with only the privileges the command needs. A deletion that fails stays claimed, the command exits with an
error, and a later run retries it after an hour. An artifact or export attempt is deleted once more 24 hours after
its first deletion, because an interrupted upload can complete after a deletion, and then leaves the cleanup queue.
The claim that moves an artifact into the discarding state records its one audit event; retries and the final
deletion record none. The serving process deletes objects only when an export attempt fails, so deployments run this
command on a schedule. The Kubernetes overlays run it every hour from the
[`trove-artifact-cleanup` CronJob](../TroveInfrastructure/apps/base/server/artifact-cleanup.yaml), and Docker Compose
runs it from its `artifact-cleanup` service.

## Artifact storage

The S3 provider uploads and reads asynchronous byte chunks with backpressure. Its
connections share one event loop, and an upload pulls a chunk only while at most 16
earlier chunks (about 1 MiB) wait for that loop, so a busy loop slows the transfer
instead of queueing the object in memory. Artifact
staging requires a known byte count and SHA-256 digest within the purpose's limit:
10 MiB for consent PDFs and 50 MiB for publication archives. A recovery row is saved
before upload. The stored object is read back and checked incrementally for exact
length and digest before becoming ready; domain acceptance retains it in the same
transaction as its referencing record. Interrupted or inconsistent transfers remain
unaccepted and eligible for cleanup.

Raw storage streams contain unverified bytes. Authorization, audit and integrity
checks belong to the domain service before disclosure. The small-artifact `Data`
conveniences and the in-memory development/test provider buffer their payloads.
Recording objects use participant/source ownership independently of study grants.
Their storage rows cannot contain a study or group, and retention matches the exact
participant and source as well as the bytes. Cleanup records a participant/source
audit event. Consent and publication artifacts retain their study ownership.

Artifacts that are expensive to derive from a stored artifact, such as one
Questionnaire extracted from a publication archive, are kept in object storage under
`derived/<source-sha256>/<kind>/<derivation-version>/<content-sha256>`, without a
database table. Publication writes the entries of its scheduled Questionnaires. A read
verifies the content digest; a missing or mismatching entry is derived once from the
source and written back; when the write fails, the read still returns the verified bytes. Artifact cleanup deletes the `derived/<source-sha256>/`
prefix with the last artifact that holds the source bytes, and the cleanup command
then sweeps entries whose kind or derivation version the server no longer reads. A
new kind is declared in `DerivedArtifactKind` and registered there; changing a
derivation's output increases its version. The sweep lists every derived key on each
run and compares against the kinds of its own build, so it runs from the same build
as the servers.

The recording staging operation requires an explicit byte budget and verifies the
stored transport bytes before returning a ready reference. The 2 GiB minus one byte
storage ceiling is a protocol limit, not a default upload allowance. Clinical
format, decompression and source-byte validation belong to recording admission;
a ready storage reference does not establish those checks or authorize disclosure.
The recording transfer service binds a client transfer UUID to one immutable
participant/source declaration: attachment path, output and measurement interval,
registered format, consent targets, encoding, and stored/source byte counts and
SHA-256 digests. Each upload attempt uses a separate object and a bounded lease.
Failed uploads release their attempt for retry; crashed attempts expire. A late
attempt cannot issue a receipt for a newer upload. No upload creates study grants.

Transport receipts are persisted with a mandatory audit event after stored-byte
verification and a second source-installation/consent check. Owned receipt lookup
remains available after withdrawal or revocation and requires a disclosure audit.
Receipts identify the exact declaration and stored bytes, with an explicit expiry
for attachment acceptance; they do not establish decoded-source validity or
clinical custody. Declarations, attempts and receipts are append-only in SQLite
and PostgreSQL. Stored and source byte budgets are separately required by the service.

Recording HTTP operations are under
`/participant/sources/{sourceId}/recording-transfers/{transferId}`:

- `POST /declaration` registers or acknowledges the exact immutable declaration.
  JSON declarations are limited to 64 KiB before decoding.
- `PUT /content` streams `application/octet-stream` with the exact `Content-Length`.
  Do not use HTTP `Content-Encoding`; a declared Zstandard payload is sent as-is,
  so its stored digest covers the transmitted bytes.
- `GET /receipt` recovers a committed transport receipt, including after a lost
  upload response. It does not renew the receipt or authorize another upload.

Registration and upload require the source-installation proof headers
and current collection authority. Receipt lookup requires participant ownership.
A changed declaration returns 409; an unknown declaration or receipt returns 404.
Collection policy admits workout-route outputs only with route consent.

`RECORDING_MAX_STORED_BYTES` defaults to 134217728 (128 MiB), and
`RECORDING_MAX_SOURCE_BYTES` to 536870912 (512 MiB). Each accepts a positive decimal
integer up to 2147483647. `RECORDING_UPLOAD_LEASE_SECONDS` defaults to 900 and accepts
1–3600 seconds. Invalid settings prevent startup. These are per-transfer limits;
they do not change event-envelope or pending-queue limits.

A clinical Bundle member can bind its recording paths to exact transfer and artifact
IDs. Admission resolves participant/source ownership before reading storage, then
checks the declared profile, format, path, decoded length, SHA-256, FHIR attachment
SHA-1 and measurement bounds. Zstandard decoding uses a bounded 8 MiB window.
Current consent and installation authority are checked again in the clinical
transaction. Artifact retention, the immutable attachment binding and verified
content evidence, clinical rows, study grants and mandatory audit commit together. Expiry or cleanup before that
transaction yields a retryable failure. Cleanup excludes clinically referenced
artifacts even if their registry state is damaged.

A SensorKit recording fetched as a query batch (acceleration, ambient light and
pressure, heart rate, pedometer, headphone motion and settings) contains independent
rows rather than one native session. Complete content verification retains the exact
earliest and latest row instants with the attachment evidence. A consent may be
granted such a recording, or the summary derived from it, only when its accepted
measurement window selects every row: point rows half-open, rows with a native
interval when they overlap. Overlap with the enclosing period alone is refused with
HTTP 403, at admission and at later attribution, and a batch without verified row
evidence cannot be granted. The retained file and its source identifier never change;
studies with different windows receive separate client-assigned row slices. Native
sessions such as electrocardiograms, wrist temperature, workout routes and heartbeat
series keep whole-overlap selection.

The client journal retains queue-owned files and transfer evidence across restarts;
`RecordingTransferDrainer` recovers upload receipts before resending bytes, and
`EventDeliveryDrainer` recovers clinical receipts before another submission. Transport
receipts alone do not permit the client to discard its files.

Study recording downloads use `GET /studies/{studyId}/data/recordings/{grantId}`.
`RECORDING_MAX_DOWNLOAD_BYTES` independently bounds both stored and decoded bytes
per download, defaults to 536870912 (512 MiB), and accepts positive decimal integers
up to 2147483647. Invalid settings prevent startup. Capacity failure is explicit
and does not change upload or collection authority.

The development SeaweedFS service receives the same `S3_ACCESS_KEY` and
`S3_SECRET_KEY` as the server, through its standard AWS credential variables.
Authentication is required to verify signed streaming chunks. Its health probe
checks that the S3 listener rejects an unsigned request. The test fixture uses only
the synthetic `trove_test` credentials and loopback connections.

For a focused memory measurement, run the large-storage test alone with a disposable
authenticated S3 service:

```sh
TROVE_TEST_S3_PORT=18333 swift test --package-path TroveServer \
  --filter ArtifactS3IntegrationTests.largeSidecarStreamsThroughRealStorageWithBoundedMemory
```

It generates 96 MiB plus one byte in 64 KiB chunks, uploads and verifies the complete
object, and deletes it. A 1 MiB warm-up upload through the same path runs first. The
test then samples the process's resident memory throughout the large upload on Linux
and requires its peak to stay less than 64 MiB above the value after the warm-up.
Earlier tests' peak memory does not count; concurrent tests in the same process
would, so measure with `--no-parallel` or alone. `EventLoopPacedBodyTests` checks the
pacing bound itself against a blocked event loop. This is
storage-transport evidence, not a measurement of the complete mobile collection and
durable-queue pipeline.

`RecordingTransferStreamingTests.largeHTTPUploadStreamsToStorageAndRecoversItsReceipt`
adds a real HTTP listener and streamed client request to the same 96 MiB workload.
It applies the same resident-growth bound, measured from just before the upload, and
paces its own client body like the storage upload. It covers authentication,
declaration recovery, HTTP upload, S3 readback and receipt persistence. Its generated
bytes are transport fixtures, not clinically valid route data; source decoding,
compression and mobile queue storage are outside that measurement.

## Profile Data Boundaries

Birth dates must be exact Gregorian `yyyy-MM-dd` values. Missing zero padding,
surrounding whitespace, timestamps and impossible dates are rejected rather than
normalized; parsing uses UTC, independently of the server's calendar or time zone.
Gender values use exhaustive API/domain mappings and a matching database check
constraint. Unsupported persisted values cannot silently become a default option.
These are representation checks, not age eligibility or clinical validation.

## Signing-Key Trust

Researchers and participants sign in to separate Keycloak realms, named by
`KEYCLOAK_RESEARCHER_REALM` and `KEYCLOAK_PARTICIPANT_REALM` with their issuers in
`KEYCLOAK_RESEARCHER_ISSUER` and `KEYCLOAK_PARTICIPANT_ISSUER`. The server keeps the
RS256 keys of each realm separately and verifies a token only with the keys of the
realm that its issuer names. A participant realm token is accepted only from the
participant app and holds only the participant role; a researcher realm token is
accepted only from the dashboard and the researcher tools and never holds the
participant role. The server's own client and its admin API reads belong to the
researcher realm. The server does not start when the two realms are equal, when
the participant role is empty, or when an issuer does not end in `/realms/` and the
name of its realm.

Successful JWKS refresh replaces the trusted set of a realm; an unknown `kid` never
falls back to another key. Trust expires after five minutes, and refresh attempts
share a 30-second cooldown. Failed refresh cannot extend that expiry. While
Keycloak is unavailable, unexpired cached keys remain usable, but expired trust
returns HTTP 503 rather than authorizing a request. Token issuer, audience and expiry are checked separately.

An unannounced replacement key may receive HTTP 401 during the refresh cooldown.
For planned rotation, publish the enabled replacement as passive before activation
and allow the cache lifetime plus a refresh margin. Retain old keys for the intended
token overlap. Removing a key or logging out a session is not an instantaneous
push to every server: for emergency key invalidation, remove provider trust and
recycle serving instances. Per-user/session revocation is a separate mechanism.

The [disposable rotation check](../TroveInfrastructure/validator/README.md#signing-key-rotation-check)
exercises real provider rollover, key retirement and outage expiry with the normal
cache settings. It does not replace deployment-wide rotation or recovery acceptance.

## Teams and Study Grants

Trove stores who may do what. Keycloak authenticates researchers and supplies the
platform administrator role; its groups and other realm roles grant nothing in Trove.

- A team is a Trove row with a random ID. A researcher realm account belongs to a
  team through an active membership with the role `admin` or `researcher`. Checks
  compare team IDs, so a renamed team keeps its members.
- A study belongs to one team. A study grant gives one membership access to that study:

  | Grant or role | Inspect data | Download and export | Read audit record | Edit and publish | Excuse tasks |
  | --- | --- | --- | --- | --- | --- |
  | `data-reader` | yes | no | no | no | no |
  | `data-exporter` | yes | yes | no | no | no |
  | `audit-reader` | no | no | yes | no | no |
  | `study-editor` | no | no | no | yes | yes |
  | `principal-investigator` | yes | yes | yes | yes | yes |
  | Administrator of the study's team | only with a grant | only with a grant | yes | yes | only with a grant |
  | Other member of the study's team | only with a grant | only with a grant | only with a grant | only with a grant | only with a grant |

  Inspecting data covers data pages, omissions, tasks, participant status, account
  attributes and the enrollment list, which records `study.enrollments.disclosure`
  with each read. Downloading and exporting covers recording downloads, frozen
  exports, their execution, manifests, indexes and downloads, and browser downloads.
  A data page names a recording attachment without its bytes.
  Inspecting is not limited to the dashboard: a `data-reader` receives each data page
  as JSON from `GET /api/v0/studies/{studyId}/data`, and `trove study data` writes the
  pages to standard output, so the reader can copy the study's point data page by
  page. Each page is audited as a disclosure. `data-reader` excludes the original
  recording files and the frozen export archives.
  Editing and publishing covers changes to the study draft and its components and
  schedules, validation, publication, language approvals, lifecycle transitions,
  invitation codes, creating draft delegations and authoring jobs. An administrator
  of the study's team does all of these without a grant. The grantor of a delegation
  and the owner of an authoring job revoke or cancel it also after losing edit access.
  The `study-editor` and `principal-investigator` grants on a study of a team, like
  the administrator role, also approve and revoke the policy of the team's inference
  connections; other connection operations need the administrator role. Every
  member of the study's team reads the study definition. No team role grants data
  access or task excusal by itself. Administrators of a team also create and delete
  its studies.
- Removing a membership ends its grants; a member added again starts without them.
- Every access check reads the stored membership and grant. Checks that guard an
  effect read them on the transaction of that effect, so a removal that committed
  first is seen. A request with a study authoring, export or team inference body
  from an account without an active membership is refused before the body is read.
- `GET /api/v0/groups` lists the teams of the caller's active memberships with the
  caller's role, and answers an empty list to a researcher without one. The study
  list carries the caller's grants on each study.
- Platform administrators hold the researcher realm role that
  `KEYCLOAK_PLATFORM_ADMIN_ROLE` names. The server reads it with the other Keycloak
  settings and does not start without it, or when it is empty, longer than 255 bytes,
  has surrounding white space or control characters, equals the participant role, or is
  one of the roles that Keycloak gives every account of the realm (`offline_access`,
  `uma_authorization`, `default-roles-<realm>`).
  A platform administrator's request needs an interactive, undelegated and unexpired
  researcher realm token with the role, and a live read that shows the account
  enabled and holding the role. The role also authorizes the platform administration
  of inference routes.
- Platform administrators list all teams with `GET /api/v0/platform/teams`, create
  teams with `POST /api/v0/platform/teams`, and rename teams. They administer every
  team without a membership. The role grants no access to a team's studies, collected
  data or audit records.
- `PATCH /api/v0/groups/{groupId}` changes a team's icon for an administrator of
  that team or a platform administrator, and its name for a platform administrator
  only. Team names are unique in Unicode NFC. The change locks the team row, reads the
  caller's membership again on its transaction and writes `team.settings.changed` in
  that transaction, whose target version records each changed field with its previous
  and new value; creating a team writes `team.created` the same way.
- Administrators of a team and platform administrators list the team's active members
  (`GET /api/v0/groups/{groupId}/members`), change a member's role and remove a
  member. Principal investigators of the team's studies also list the members. A team
  keeps at least one administrator: demoting or removing its last active administrator
  answers 409, also for a platform administrator, who restores a team without an
  administrator by promoting a member. A platform administrator who is not an
  administrator of the team does not change the role of their own membership. A
  removal revokes the membership's study grants and the team's pending, unexpired
  invitations for the identity recorded at the member's last sign-in, in the same
  transaction. A removal and a demotion from administrator also revoke the team's
  pending, unexpired invitations that the member created.
- An administrator of a study's team grants and revokes every study grant
  (`/api/v0/studies/{studyId}/access-grants`); the study's principal investigator
  grants and revokes `data-reader`, `data-exporter`, `audit-reader` and `study-editor`. Both may grant
  to themselves. Grants go only to active members of the study's team. A study has one
  principal investigator; naming another revokes the current grant in the same
  transaction. The platform administrator role grants nothing here.
- Administrators of a team and platform administrators invite people to the team with
  a team role (`/api/v0/groups/{groupId}/invitations`), list and revoke invitations,
  and complete the invitation form from the people who signed in before
  (`/api/v0/groups/{groupId}/invitation-candidates`). An invitation names one identity:
  an account name from the researcher token claim that `KEYCLOAK_IDENTITY_CLAIM` names,
  which a deployment with an identity provider sets, or else a verified email address.
  Values are ASCII and compared in lowercase. A value with `@` needs a domain listed in
  `TEAM_INVITATION_DOMAINS`; without the setting, it must be the identity of a person
  who has signed in before. Invitations expire after 14 days by default and after at
  most 30 days. A team has one pending invitation per identity.
- Clients call `POST /api/v0/team-invitations/accept` after sign-in. For a caller whose
  token carries an identity, it records the identity, a verified email address and the
  name, then accepts the pending invitations for the identity: it adds a membership
  bound to the caller's issuer and subject, or raises the role of the caller's
  membership, and never lowers one. The acceptance is audited with the inviting
  administrator as initiator, and a raised role also as `team.member.role.changed`. An invitation that the caller created, or that is not
  newer than the caller's last removal from the team, grants nothing, and a removal
  also revokes the pending invitations for the member's recorded identity. Recorded
  people are removed 365 days after their last call. `KEYCLOAK_IDENTITY_CLAIM` names a
  claim that the account holder cannot edit, such as `preferred_username`: the researcher
  realm sets the username from the identity provider's claim at every sign-in and does
  not let the account holder change it. Registered claims and profile claims
  that the account holder can edit, such as `email` and `name`, are refused. The AWS
  cluster configuration sets `preferred_username` for a deployment with an identity
  provider ([team invitations](../TroveInfrastructure/AWS.md#team-invitations)). The
  local stacks name email addresses and list `example.com`, the domain of their accounts.
- A deployment names initial teams in `INITIAL_TEAMS`, a JSON array such as
  `[{"name": "Example Lab", "administrators": ["jdoe"]}]` with up to 50 teams of 1 to 20
  administrators each. The administrators are identities as invitations name them, and the
  server does not start when a name or an identity is invalid or repeated, or an identity with
  `@` is outside `TEAM_INVITATION_DOMAINS` when the setting lists domains. At each start, the
  server creates every listed team that it has not provisioned before, with a pending
  invitation with the role `admin` for each identity that expires after 30 days, and records
  the name in `initial_teams`. A team with the name that exists already is recorded without a
  change and audited as `team.initial.recorded`. Replicas that start together create each team
  once. The changes are audited with the actor `urn:trove:system`/`initial-teams`. A recorded
  name is never provisioned again, so later starts leave a renamed or deleted team, a revoked
  invitation and a removed member as they are, and ignore a team that was removed from the list
  or whose administrators changed in the list. A name added to the list is provisioned at the
  next start. Every start validates the whole list, also teams provisioned before, so remove a
  provisioned team from the list before narrowing `TEAM_INVITATION_DOMAINS` to exclude one of
  its administrators. A created team's identifier is the UUID version 5 of its stored name in
  the namespace `1b671a64-40d5-491e-99b0-da01ff1f3341`, which OpenTofu derives with `uuidv5`,
  so deployment configuration can name the team before the server creates it.
- Every change of a member, a grant or an invitation is audited in its transaction
  with the acting identity: membership and invitation events in the team's scope,
  `study.access.granted` and `study.access.revoked` in the study's scope. Writers of
  teams, members, invitations and grants, study creation and draft deletion lock the
  team row first, then invitation rows, then the study row, then membership rows, then
  grant rows. Inference credential writers also lock the team row first. Draft
  validation and publication lock a study first and reach the team row only through
  foreign-key checks, which do not wait for the team lock of these writers.
- Work that runs without a token, such as a queued export or a browser download,
  and consequential work, such as publication, hosted authoring and inference
  connections, also read the account from Keycloak and are refused when it is
  missing or disabled. Apart from the platform administrator role, the account
  status is the only authorization fact read live.

The membership and grant tables, their runtime privileges and the triggers that make
removal, revocation and acceptance final are described in
[the schema](Sources/TroveServer/Migrations/Postgres/CreateTeamMemberships.swift).
Local stacks give their seeded accounts memberships with the `seed-team-membership`
command (see [Commands](#commands)).

## Inference Provider

A deployment can give its initial teams an inference provider for hosted authoring without a
manual step. The configuration lives in the deployment, not in the code: OpenTofu renders it
from the site values, as [AWS.md](../TroveInfrastructure/AWS.md#inference-provider) describes,
and the database operator applies it before the server starts.

- `INFERENCE_CONFIGURATION_FILE` names the route file and `INFERENCE_KEYS_FILE` the keyring that
  seals platform credentials. The deployment's route has the identifier `provider`, the
  provider's OpenAI-compatible Responses endpoint and model, and binds the initial teams by
  their identifiers and the platform credential vault of the deployment. Its upstream allowance
  is `deployment-provider`.
- `INFERENCE_ALLOWANCE_LIMITS` lists the daily token allowances as a JSON array such as
  `[{"id": "deployment-provider", "dailyInput": 5000000, "dailyOutput": 1000000}]`.
- `INFERENCE_CREDENTIAL_SOURCE` names the secret that holds the provider's key, as
  `aws-secrets-manager/REGION/NAME` in the account of the workload role or as
  `projects/NUMBER/secrets/ID` in Google Secret Manager, whose latest version is read.

`provision-inference` runs with the schema owner's login, which alone may register routes and
set allowances. It sets each listed allowance and registers each route: generation 1 when the
route is new, the next generation when its evidence changed, and nothing when it is unchanged.
A changed route without its next generation, a skipped generation, a changed allowance
identifier and a retired route stop the command. For a route with a platform credential vault it
keeps one platform credential per route generation, with a name-based identifier. When that
credential has no version yet, the command registers, writes and activates it through the calls
of a platform administrator, so the vault holds the sealed key with its write receipt and the
audit history records each step with the actor `urn:trove:system`/`inference-provisioning`. The
first generation's credential holds the key from the source. A later generation's holds the key
of the latest earlier generation's credential that held a key, read from the vault, so a key that
an administrator rotated carries over and the source is not read again. A credential that never
held a key, such as an unconfirmed one that an administrator revoked, is skipped, and without an
earlier key the source is read. When an administrator revoked the credential that held the key,
the command creates none for the new generation, reports it, and a platform administrator
registers one. The version records the credential that its key was carried from. Revoking that
credential, at any time, also revokes every credential whose current version still carries its key,
with one audit event each, and refuses a carry that is still running. A key that was imported from
the source or that an administrator rotated since stays. A key that a person enters counts as a new
key in every route, also when it equals an earlier one, so a key that was entered again by hand is
not found. To withdraw a key itself, revoke it at the provider as well. A rotation cannot come in between, because
the earlier generation is no longer registered. Once a credential has an active or retired version
or is revoked, later runs leave it unchanged; platform administrators rotate and revoke it like any platform credential.

The command assigns the credential to each route team that exists, except a team whose latest
assignment of a credential of any generation of the route is revoked. It selects the route as the
platform default when no default was ever selected or when the command selected an earlier
generation of the route, and grants that default to each route team without an eligibility record
whose latest eligibility record for a default of the route is not a revocation. The latest
decision of an administrator, a revocation or a restored assignment or grant, therefore stays in
every later generation. A team still creates its connection and
approves its policy as for any route. The route binds the initial teams by their name-based
identifiers, so a team that existed under its name before the deployment listed it keeps another
identifier and is not reached; the command names such teams in a warning. The command prints
team names and counts, never identities or keys.

A secret store that refuses a write, for example while a new role's permissions propagate,
changes nothing; the command names the error and fails after its report, so the operator Job
fails, the sync runs it again, and the next run writes again. When the response
to a first write is lost, the next run locates the version that the attempt created by its
request identifier, verifies it and activates it, which AWS Secrets Manager supports. When the
vault cannot locate it, as with Google Secret Manager or when the attempt created no version,
the command looks once more after 30 seconds, when no other run can still be writing it, and then
reports the credential as unconfirmed: a platform administrator revokes it and
registers a credential with the provider's key. A lookup that the secret store refuses leaves
the write pending and fails the command, so the next run looks again.

## Directory Lookup

A deployment can connect the invitation form to its institution's LDAP directory. With a
directory, `GET /api/v0/groups/{groupId}/invitation-candidates` adds people from the
directory after the people who signed in before, and
`GET /api/v0/groups/{groupId}/invitation-identity` reports whether the directory knows an
identity before it is invited. `GET /api/v0/team-invitations/policy` reports whether the
deployment has a directory. Without `DIRECTORY_URL`, the form and these routes behave as
without the feature, and `invitation-identity` answers 404.

| Setting | Value |
| --- | --- |
| `DIRECTORY_URL` | `ldaps://host[:port]`, or `ldap://host[:port]` for StartTLS. Turns the lookup on. |
| `DIRECTORY_BIND_DN` | Distinguished name of the application's credential. |
| `DIRECTORY_BIND_PASSWORD_FILE` | Absolute path of a file with the credential's password, mounted from the deployment's secret store. |
| `DIRECTORY_SEARCH_BASE` | Subtree that holds the people. |
| `DIRECTORY_IDENTITY_ATTRIBUTE` | Attribute with the identity that invitations name: the account name, or the email address when invitations name email addresses. Default `uid`. |
| `DIRECTORY_NAME_ATTRIBUTE` | Attribute with the name. Default `displayName`. |
| `DIRECTORY_EMAIL_ATTRIBUTE` | Attribute with the email address. Default `mail`. |
| `DIRECTORY_OBJECT_CLASS` | Object class of people. Default `person`. |
| `DIRECTORY_RESULT_FIELDS` | Fields besides the identity that results may contain: `name`, `email`, both, or none (the default). |

The server does not start when a value is invalid, when another directory value is set
without `DIRECTORY_URL`, or when the password file cannot be read or is empty.

- **Transport.** Each request opens a TLS session to the directory, binds with the
  credential, searches and unbinds. With `ldap://`, the server upgrades the session with
  StartTLS and fails before the bind when the upgrade does not succeed, or when the directory
  sends anything after its StartTLS answer before TLS is in place. The server checks
  the directory's certificate and host name against the system roots and the authority in
  `TLS_CA_FILE`, and requires TLS 1.2 or later. A request ends within 5 seconds, including
  the connection and TLS; the search asks the directory for at most ten entries within that time,
  and a session that receives more than 32 messages ends.
- **Search.** A query matches people of `DIRECTORY_OBJECT_CLASS` whose identity or email
  address starts with it, or whose name contains each of its words in order. The server
  requests and matches only the identity and the allowed fields. Filters are sent as BER
  structures, so characters such as `*`, `(` and `\` in a query are matched as themselves.
  A field that the directory withholds from the credential is omitted, and an entry
  without a valid identity of the deployment's kind is skipped. Suggestions with `@` outside
  `TEAM_INVITATION_DOMAINS` are left out, and checking such an identity answers 400, because an
  invitation could not name it.
- **Access.** Only administrators of the team and platform administrators search or check
  identities; others receive 403 before the directory is asked. The directory never grants
  access: an invitation is accepted only by a person who signs in with its identity, and
  invitations are created and checked as without a directory.
- **Records and limits.** The server stores nothing that the directory returns; a person is
  recorded only when they sign in. Each search and check is audited as
  `team.directory.searched` in the team's scope with the acting identity and the kind of
  request (`search` or `lookup`), without the query or the people found. A person makes at
  most 60 directory requests per minute across all teams and server instances. Beyond them the
  directory is not asked: `invitation-candidates` returns the people who signed in before with
  `directory` set to `limited`, and `invitation-identity` answers 429. A directory that does not answer leaves the people
  who signed in before in `invitation-candidates`, with `directory` set to `unavailable`,
  and makes `invitation-identity` answer 503. Logs name only the kind of failure.

The integration tests run against a disposable OpenLDAP directory with synthetic people
([test directory](tools/test-directory)), as described under [Tests](#tests).

## Delegated Draft Access

The public `trove-cli` and `trove-draft-editor` identity-provider clients use
authorization code with S256 PKCE, the registered loopback callback
`http://127.0.0.1:8765/oauth/callback`, and five-minute access tokens. They have no
client secret, password grant, or service-account flow. The existing development
password client remains a local fixture and is not accepted by production policy.

The server classifies clients from the verified token's `azp` claim. A draft-editor
client cannot acquire ordinary researcher or participant access by omitting its
`Trove-Delegation-ID` header or receiving additional identity-provider roles. The
header selects a persisted grant; it conveys no authority by itself. Grants bind
one study, researcher identity, registered client, preset, and expiry of at most
24 hours. Inspect grants allow draft reads; edit grants additionally allow edits
and validation. Neither preset permits publication, participant-data access,
invitations, audit access, credential management, or further delegation.

This first flow binds the delegated token's subject to the grantor. It does not
support unattended service-account delegation. Before delegated work, the server
reads the grantor's current enabled status, effective roles, and complete group
memberships from Keycloak. Missing, unavailable, oversized, or incomplete responses
fail closed. These reads are not cached and happen outside database locks.

Every draft operation authorizes through one check, `DelegationAuthority`, at each
of its stages: admission of work, its execution, applying a change, and disclosing
a result. Each stage prepares its own decision, which is valid for that stage only
and for 30 seconds, and rechecks it in the study-locked transaction that performs
the effect. Reads disclose; edits, grant changes, publication and validation
candidates apply; validation reads the draft in the execution stage and releases
its findings only after a disclosure recheck once the validator returns. Queued
work executes as the principal recorded at admission (identity, client and grant,
never taken from a request body). Without a token to vouch for it, execution
always reads the principal's Keycloak account, and a queued principal
cannot admit, apply, disclose or publish. Every stage reads the principal's team
role on the study-locked transaction; every stage except a read of the draft also
reads the principal's `study-editor` and `principal-investigator` grants there.

Application-grant checks, protected effects, and mandatory audit persistence use
the same study-locked transaction as revocation. An operation ordered before
revocation may complete; subsequent operations cannot use the grant. Result
disclosure requires a committed authorization and audit decision. Already sent
bytes or dispatched external requests cannot be retracted. A disabled Keycloak
account is observed on the next live check, not atomically committed with the
application database.

Grant lists are cursor-paginated (default 50, maximum 100). Researchers see their
own grants; administrators of the study's team inspect and revoke all grants for that
study. A grantor revokes their own delegations also after losing edit access.
Each grant lists the operations its preset allows. Returned metadata never
includes OAuth credentials.

## Study Data Access

`GET /api/v0/studies/{studyId}/data?limit=20&versions=current&before={cursor}`
requires an interactive researcher with the `data-reader`, `data-exporter` or
`principal-investigator` grant on the study (see
[Teams and Study Grants](#teams-and-study-grants)). Neither administration nor the
`audit-reader` grant implies clinical-data access. A grant change applies at the next request.
Delegated draft clients cannot use this route.

The response contains derived FHIR R4 collection Bundles encoded as Base64 so
ordinary JSON clients cannot round clinical numeric values. Decode the bytes with
a FHIR-aware, decimal-preserving reader. Each record identifies its selected
output addresses, original source profiles and `isCurrent` status. Source
profiles are lineage, not conformance claims for the filtered resources. Stable
study subjects use enrollment UUIDs under `urn:trove:study:{studyId}:participants`;
they do not depend on source keys, app installations or a request host. Exact
grant identifiers provide study-scoped derivation lineage.

Each page selects at most 100 complete records and 1024 outputs, reads one bounded custody record at a time,
and verifies its retained digest before projection. A single transaction holds
participant/enrollment locks, rechecks the selected outputs and researcher access,
and persists `study.data.disclosure` intent before returning a page. The audit
target is the response page ID; it records intent, not proof of network delivery.
Audit failure releases no clinical data. Responses carry `Cache-Control: no-store`.

Current mode returns only the selected current version; history mode includes
superseded versions with `isCurrent: false`. Withdrawal and source retraction
exclude data in both modes, while enrollment end alone preserves eligible history.
The cursor is scoped to the study/version view and grants no access itself. A
changed selection or invalidated cursor requires a fresh first page; newly
attributed historical data also requires restarting. These are live pages, not a
frozen dataset snapshot. The default response budget is 24 MiB, configurable up to 96 MiB, including Base64
and JSON overhead. Capacity failure returns HTTP 503 without a partial page or
audit intent; request fewer outputs to reduce page size.

### Frozen study exports

`POST /studies/{studyId}/exports` captures eligible clinical outputs and task
occurrences for participants whose enrollment has not been withdrawn. It includes
occurrences whose performance windows open at or before `capturedAt`, with the state
each had at capture. Creation, execution, every manifest and index read,
and every download require a researcher with the `data-exporter` or
`principal-investigator` grant on the study, recheck every member under the
participant and enrollment locks, and record audit intent before returning anything.
A withdrawn enrollment, a retracted record or a changed accepted
result denies the whole export. Execution writes one NDJSON file once; later
downloads return the same bytes. The executed file, at most the configured page byte
limit, stays stored with its export job.

Creation selects the export's clinical events once, in descending receipt time and
event ID order, after it has locked every selected participant and enrollment. On
PostgreSQL the selection is one snapshot behind a transaction-local cursor. Creation
holds these locks until it commits, so event acceptance, retraction, withdrawal and
consent changes for those participants wait. Each page of events reads its outputs
again as currently eligible and leaves out an output that is no longer eligible. An
event that becomes eligible only after the selection, such as by a retraction
reversal, is not added.

Task occurrences are exported in the experimental Grove Study Exchange
(`org.grovealliance.fhir.study`): one `grove-study-questionnaire-task` Task per
occurrence and, for a completed one, its accepted `grove-questionnaire-response`
version. An occurrence the participant attempted but could not complete is
`failed` at the failure time its device reported. A completed Task changes at the
time the server accepted the response, which can follow the window end when the
response was authored within it and can precede the authored time by up to five
minutes when the device clock runs ahead; a `ready` Task whose window ended counts as missed
at capture and can still become `completed` or `failed` while the enrollment is
open. The study package profile binds only `ready`,
`completed` and `cancelled`, so a `failed` Task does not conform to it.
An occurrence the study excused is `cancelled` with the status reason
`excused`, and one a later revision adoption removed is `cancelled` at that
adoption; when either happened after the performance window ended, the Task stays
`ready` and counts as missed.
`authoredOn` is the time the server recorded the occurrence's assignment.
The response keeps its answers, status, language, authored time and
extensions and contained resources; its identity, subject and version come from the
completion receipt, and `author` and `source` are not exported. Each published revision that
schedules a questionnaire retains `task-definitions.json`, the protocol
PlanDefinition and the questionnaire ActivityDefinitions its Tasks instantiate; the
export repeats them with the exact Questionnaires. Set `TROVE_STUDY_CANONICAL_BASE`
to the deployment's stable HTTP(S) namespace for these definitions. Validating or
publishing a draft that schedules a questionnaire fails without it, and a changed
value never changes an earlier revision's definitions. A performance window without
an end has no deadline.

### Device unit identifiers

Each published revision states whether its study receives facts that identify one
physical device unit. The study's collection configuration sets it, through the web
editor or `receivesDeviceUnitIdentifiers` in a study patch, and it is off by default.
A study receives these facts for a record only when every one of its grants for the
record's event comes from a revision that receives them. Data pages and recording
downloads make the same decision, whichever page or grant identifier leads to the
record. An invalid or unknown policy, or a grant whose publication does not match,
fails the request instead of releasing data, and such requests keep failing until the
stored data is repaired.

Otherwise the derived Bundle withholds them and its derivation Provenance adds the
policy `urn:trove:device-unit-identifiers-withheld`:

- Recording and host Devices keep only status, type, manufacturer, model number,
  versions, parent, patient, the UDI device identifier, issuer and jurisdiction, and
  model, manufacturer and UDI label names. Serial and lot numbers, dates, other UDI
  data, names a person gave a device and every identifier are removed.
- Application Devices follow the same list and also keep their user-friendly name and
  the bundle identifier. When HealthKit assigned the bundle identifier to one iPhone or Apple Watch (`com.apple.health.` followed by a UUID, in
  any case), the Device is treated like a recording Device.
- A reference to a Device keeps only its address and type, so its display text does
  not name the unit.
- The HealthKit source revision loses its source name and bundle identifier when that
  bundle identifier is device-assigned, and readable sync identifiers scoped to such a
  bundle identifier are removed.
- The HealthKit metadata entries `HKDeviceSerialNumber`, `HKDeviceName` and
  `HKUDIProductionIdentifier` are removed.

References are never removed, so the graph stays closed. Producer free text, such as
notes, is not filtered. The `device` and `originDevice` columns of tabular recordings
are strings the producer states (Grove writes the product type) and are not checked at
admission; the photoplethysmogram format has no device column. These recordings are
released unchanged. Clinical-record documents are released as issued: they are the
care record, collected under their own consented requirement. Native, provider and
FHIR collection recordings are opaque payloads that can carry unit facts: for a study
that does not receive them, their recording document keeps its title, description,
size and hash but has no content or download location, and the download route returns
HTTP 403 before reading storage or recording a disclosure. A grant under a withholding
revision that is attributed while the file is prepared also gives HTTP 403, before the
disclosure is recorded. Such a study cannot obtain these recordings.

The rule applies only to disclosure. Retained bytes, record identity, deduplication,
receipts and retractions never depend on it.

### Omitted records

`GET /api/v0/studies/{studyId}/data/omissions?limit=50&before={cursor}` requires the
same researcher and grant as data pages and commits a
`study.omissions.disclosure` intent before it returns. It counts the study's
omitted source records by stream, kind and reason code, and pages the entries
newest first. An entry names the record's native identity, stream, measured
interval, origin and reasons; it never contains clinical content.

Participant apps submit entries through
`POST /api/v0/participant/sources/{sourceId}/omissions` with the installation
headers, and the provider worker retains Withings converter omissions while it
stages a page. Each target consent is authorized as a record output is: the consent
belongs to the participant, its enrollment is not withdrawn, the exact publication
matches, and the accepted window selects the stream and interval. Omissions of a
withdrawn enrollment are excluded from the page. Entries and targets are
append-only; a client-assigned identity binds one content, and a retry may add a
target that is authorized at that time.

File-backed recording attachments in a derived Bundle point to a study recording
download route, using one of that output's exact grant identifiers and the page's
current/history selection. These locations require an authenticated researcher with
the `data-exporter` or `principal-investigator` grant on the study. They are not bearer links. Original custody
documents and their attachment paths remain unchanged.

A recording download checks study eligibility before reading storage. For a query
batch it also proves again that the grant's exact consent window selects every
verified row; a grant without that proof returns HTTP 404 and releases no bytes.
Study data pages apply the same rule to the recording document and its derived
summary and fail with HTTP 500, without a disclosure audit, instead of releasing or
silently omitting such an output.
The server then stages and verifies the complete stored and decoded bytes in private, unnamed temporary
files. Zstandard decoding uses an 8 MiB window and file reads use 64 KiB chunks.
Compressed preparation can hold both a stored and a decoded temporary file; neither
whole representation is collected in memory. It then rechecks the same grant,
withdrawal/retraction state, current version, researcher access and token expiry,
and commits `study.recording.disclosure` before returning bytes. The audit target is
the exact study grant and its version view. No database locks span storage reads.

The response contains the original registered source bytes, matching the FHIR attachment's size and hash,
with `Cache-Control: no-store`. Retained files outlive transfer expiry. Failed
verification, storage or capacity checks return HTTP 503 without a successful
partial recording; changed eligibility and failed audit also prevent disclosure.
Stream the response to a bounded destination rather than collecting it into memory. Binary
`application/octet-stream` transport preserves the payload without JSON re-encoding;
`X-Recording-Content-Type` carries the validated original attachment media type,
encoded as one URI component. Generated clients decode it automatically; direct
HTTP clients decode it once before checking the registered media type.
The filename suffix comes from that registered type.

A file HealthKit stores with a clinical record arrives as a Clinical Record Attachment
document in the registry's `source-file` format, one verified upload per file, beside the
record's document, which references the record's provider resource as another verified upload,
as it does for a record without files. A record binds its resource and at most 128 files, and
an omission names at most 129 reasons, enough for every file left out of such a record.
Admission accepts that format only under the HealthKit attachment profile and a clinical
record's source type, checks the declared media type against the registry
pattern, and verifies size, SHA-256 and the document's SHA-1 against the uploaded bytes. A
record whose attachment or resource upload is missing or differs, or whose document carries
the resource inline beside file uploads, is refused as a whole. Each attachment has its
own grant under the record's requirement and download clock, a consent selects the record and
all its files together, and downloads, withdrawal, retraction and exports apply to it as to
any other recording. Like the record itself, its file is released unchanged to a study that
does not receive device unit identifiers; the response states its declared media type.

## Study Audit Access

`GET /api/v0/studies/{studyId}/audit-events?limit=50&before={auditEventId}`
requires the `audit-reader` or `principal-investigator` grant on the study, or the
administrator role in the study's team. `audit-reader` grants no data access.

Only the selected study's matching group-scoped records are visible. Participant
source history, other studies and historical rows without group scope are excluded.
Results contain governed identifiers and operation metadata, not clinical payloads
or contact details. Pages are capped at 100, use descending database timestamp/ID
ordering and reject unknown or foreign cursors. A fresh first page includes newer
records; pagination is not a frozen export. Every returned page, even empty, needs
a committed disclosure intent and has `Cache-Control: no-store`.

Each authenticated request receives a server-generated audit correlation ID.
Services carry that context explicitly into database transactions, so an event's
custody record and its study grants share the same ID. A retry is a new request;
it does not rewrite the original acceptance records. Client-supplied correlation,
revision, and initiator headers do not establish audit evidence.

Set `APPLICATION_REVISION` to the actual immutable deployment revision. It accepts
1–128 ASCII letters, digits, or `-./:_`; invalid configuration prevents startup.
An unidentified local build may omit it, producing `null`, not a fabricated build
identity. This deployment assertion is not a substitute for verified release
provenance. Each `cleanup-artifacts` invocation also has one correlation ID and
the configured revision. Its actor is the cleanup service; shell access alone
does not identify a human initiator.

## Service Transport

`APP_ENVIRONMENT=production` requires certificate- and hostname-verified TLS for
PostgreSQL and HTTPS for Keycloak, S3 and any configured FHIR validator. Plaintext
services are permitted only in explicit development mode. URLs cannot include
credentials, queries or fragments. Service requests never follow redirects; configure
the final endpoint, including the correct S3 region. The validator URL must have
exactly `/validate` as its path. Leaving it unset disables event admission, while an explicitly
invalid URL fails startup.

All clients share the same TLS policy, with TLS 1.2 as the minimum. System trust is
retained. For private infrastructure, `TLS_CA_FILE` may name an absolute path to a
PEM CA bundle of at most 1 MiB. Unreadable, empty or invalid bundles fail startup;
there is no verification bypass or plaintext fallback. Mount the CA bundle read-only
in both runtime and schema-operator containers, and restart after certificate changes.
During CA rotation, distribute a bundle containing both trusted roots before replacing
leaf certificates; remove the old root after clients have restarted. The operator's
separate `psql` process needs its own `PGSSLROOTCERT` pointing to the matching bundle
with `PGSSLMODE=verify-full`.

Production serving also requires `TLS_CERTIFICATE_FILE` and `TLS_PRIVATE_KEY_FILE`,
absolute paths to a PEM certificate chain (leaf first) and its unencrypted private
key, each at most 1 MiB. Mount them read-only only in serving pods. Missing,
unreadable, malformed or mismatched identity files fail before service connections;
there is no plaintext listener alongside HTTPS. Database initialization and artifact
cleanup do not need these files. Development may omit both to serve HTTP; partial
or invalid explicit configuration still fails. New connections check the identity
files for changes at most once a minute, so a renewed certificate applies without a
restart. A replacement that cannot be read or does not form a valid pair keeps the
loaded identity in use and logs a warning.

The application owns HTTP connection lifecycle for identity, storage and validation;
storage shutdown releases its credentials without shutting down another service's
HTTP connections. Ingress must verify the backend's certificate and hostname.
Network isolation and certificate issuance are deployment responsibilities.

## Refresh Notifications

The server asks a participant's devices to refresh their collection plans after a
withdrawal, a source or installation revocation, a new enrollment (which resolves
its end) or a consent that adopts a revision. Each notification is an APNs
background notification with the payload `{"aps":{"content-available":1}}`, push
type `background`, priority 5 and immediate delivery only. It contains no study,
participant or clinical content. Sending starts after the change has committed and
cannot fail or delay the command; failures are logged without device tokens. A
token that APNs reports as unregistered or invalid is removed if its registration
is still current. Each account keeps
its 16 most recently registered tokens, and registering a token moves it from any
other account.

Notifications are sent only when a deployment sets both `APNS_CONFIGURATION_FILE`
and `APNS_KEY_FILE` to absolute paths. Without them, registration still succeeds and
no notification is sent; only one of them fails startup. The configuration file is
a regular file that is not writable by group or others:

```json
{"version": 1, "keyID": "ABC123DEFG", "teamID": "TEAM123456", "topic": "org.troveplatform.app", "environment": "production"}
```

`keyID` and `teamID` are the 10-character APNs authentication key and team
identifiers, `topic` is the app's bundle identifier, and `environment` is `sandbox`
for development builds or `production`. `APNS_KEY_FILE` names the APNs
authentication key in PEM (`.p8`) form; it must not be readable by others or
writable by group. The server signs ES256 provider tokens with it and sends over
HTTP/2 to the environment's APNs host, which must satisfy the outbound transport
policy above.

## Participant Data Sources

Participant identity is the verified token's exact issuer and subject pair. Each
participant has one logical source per native repository (`healthkit` or
`sensorkit`). `POST /participant/sources` registers an installation UUID and
credential against that source. Reinstalling or registering another device
preserves the source's key ID/epoch, identifier root and repository scope.
Registration returns public source and installation descriptors, without key bytes.
Retries require the original credential and return retained state, including
permanent revocation. An approved provider connection uses a separate server-worker
source bound to its registration.

`POST /participant/source-installations/{registrationId}/identity` requires both
verified account ownership and the installation credential. It recovers the
server-provisioned HMAC key only for active source and installation records, commits
a disclosure audit before returning it, and sends `Cache-Control: no-store`.
Missing or unverifiable key material never creates a replacement identity. The
client derives all thirteen Grove namespaces from the explicit root, key ID and
epoch, and uses the returned repository scope for conversion. Matching native IDs
under this context retain their identity across installations; distinct native
IDs are not merged by matching measurement values or timestamps.

Installation revocation is independent of logical-source revocation. The verified
owner can revoke a lost installation without its credential. Both forms preserve
history and cannot be reversed. Registration and key possession are not provider
attestation, enrollment, consent or a study data grant. Identity keys are separate
from optional installation signing keys.

Serving processes require `SOURCE_IDENTITY_KEYRING_FILE`, a restricted regular file
containing a version-1 JSON object with `currentKeyID` and a `keys` array of
`{id, keyBase64}` entries. Each encryption key must be exactly 32 bytes in canonical
base64; retain historical keys during rotation. The server encrypts each participant
identity key with AES-256-GCM bound to its complete ownership and identity context.
Rewrapping changes storage encryption without changing resource identities. No
production fallback generates a deployment key. Ephemeral UI-test databases use
an explicitly ephemeral keyring.

For a fresh native development database, initialize the keyring once from
`TroveServer/`:

```sh
mkdir -p .secrets
chmod 700 .secrets
swift run --force-resolved-versions TroveServer create-source-keyring --output "$PWD/.secrets/source-keyring.secret"
```

Set `SOURCE_IDENTITY_KEYRING_FILE` in the local environment to that absolute path.
The command does not connect to application services, prints no key material, and
creates an owner-only file. Existing files, including empty files and symlinks, are
never replaced. If initialization fails after creation, inspect the incomplete
file explicitly before retrying. Back up the keyring separately with the database;
loss of an encryption key prevents recovery of identities encrypted under it.
Retain historical keys when adding a new current key, then restart serving processes.

Clinical writes require `Trove-Source-Installation-ID` and `Trove-Source-Credential`
headers in addition to account authentication and source ownership. Single-event,
batch and Bundle admission check installation authority before validation and again
under the participant transaction lock shared with revocation. Each record commits
independently; revocation during a batch preserves accepted records and rejects later
writes. Attribution commands require the same proof; a revoked installation can
replay a retained command but cannot create new grants. Receipt lookup remains an
owner-authorized read and requires no installation credential.

Before activating shared-source collection, verify cross-device deletion, deployment
recovery and the complete client lifecycle on physical devices.
The registration endpoints accept no health data.

## Event Admission

`POST /participant/sources/{sourceId}/events` accepts a JSON envelope with
`eventBase64` and `targets: [{consentId, outputFullUrls}]`. Base64 carries the exact
original Grove Mobile record as a one-record Bundle; no FHIR values are re-encoded.
Targets name immutable consent records and exact clinical output addresses, not
mutable enrollment revisions. Default budgets are 6 MiB for the envelope and
4 MiB for decoded event bytes; configured ceilings are 24 MiB and 16 MiB
respectively. Structural limits are 512 resource nodes, 16 distinct consents and 512 KiB for
normalized target intent. Study targets do not appear in URLs.

HealthKit records may also carry the original lowercase sample UUID as an
unroled identifier under the registered source's
`<identifierRoot>/NamingSystem/healthkit-native-record` namespace. Retraction
targets use Grove's existing native-identifier extension. The receiver retains
these exact bytes and checks the store namespace; native UUIDs never supply
source ownership, consent, retraction authority or revision selection. Existing
records without this optional evidence remain admissible. The study data endpoint
preserves this evidence in authorized derived exports.

A SensorKit sleep-session Observation may instead carry its `SRSleepSession.identifier`
under the SensorKit source's `<identifierRoot>/NamingSystem/sensorkit-sleep-session`
namespace. The receiver accepts it only as canonical UUID text, entirely uppercase or
entirely lowercase, retains it verbatim like the native UUID and preserves it in
authorized derived exports. It takes the place of the record UUID on that Observation.

A primary HealthKit Observation or DocumentReference that carries its native
UUID, the writer-record identity and exactly one writer-record version may also
carry one readable HealthKit sync identifier, typed only
`healthkit-identifier-type#healthkit-sync-id`, under
`<native UUID system>/healthkit-sync-identifier/<bundle identifier>`, where the
native system names an authority and has no query or fragment, as Grove requires
before it discloses one. Its text
is retained verbatim and treated like the native UUID: it is never an identity,
entry key, deduplication key, version selector, receipt or retraction target, and
derived exports preserve it. A sync identifier anywhere else, more than one, or
one under a Grove identity system fails the record, and so does one without the
native UUID beside it or under any other system.

`StudyDataQuery` provides the internal selection layer for the study data endpoint. It returns
at most 100 exact output addresses per page, deduplicates overlapping consent
grants, and applies the same study, withdrawal, retraction and derivation rules as
the grant-count diagnostic. Current-version selection never falls back to an older
authorized record when the actual current record is not granted to that study.
History mode labels superseded versions but still excludes withdrawn or retracted
data. Enrollment expiry ends acquisition without erasing eligible retained history.
Pages use stored receipt time and node identity; invalidated cursors and newly
attributed historical records can require restarting at the first page.

`StudyDataQuery.fence` rechecks a captured page while holding participant locks,
then enrollment locks, in the same order as admission. It returns every exact
consent/publication grant for those outputs and their enrollment end dates.
Withdrawal, retraction or a changed current version invalidates the captured page;
the query never fills it with new candidates whose owners were not locked. Keep
the transaction open through projection and disclosure-intent persistence.

`StudyPointExport` assembles a derived FHIR R4 collection Bundle for one retained
record and one enrollment. Its `study-point-view-v1` policy preserves exact
numeric tokens, native UUIDs, readable sync identifiers, writer facts and conversion Provenance. It selects
only granted observations or recording documents and their necessary device graph, uses a stable
study-specific logical patient identity supplied by the caller, and includes the
exact historical ResearchStudy/PlanDefinition/ResearchSubject context for each
output's grants. Overlapping revisions do not duplicate the observation.

File-backed recording views use the hash and measurement bounds verified at
admission and retained with the immutable attachment binding. Page projection
checks this evidence against the original document and transfer declaration without
fetching or decoding the recording again. Retained bindings outlive transfer expiry.
Listing a document does not establish that its storage object is currently available
or authorize a separate download.

The derived Bundle has a new identity and separate receiver derivation Provenance
whose source identifiers name the study's exact grants. Original custody bytes
remain unchanged. Original Patient demographics, QuestionnaireResponse answers and
producer participation graphs are excluded; questionnaire lineage retains only its
logical business identifier. Copied narratives, administrative tags/source URLs,
producer policy/purpose annotations and immutable representation/profile claims
are removed; security labels remain, and changed resources carry `SUBSETTED`.
Original profile names remain in internal lineage. This is structural study isolation, not anonymization
or free-text redaction; permitted clinical notes and source facts remain governed
data. Bounds are 8,192 exact grants and 4,096 assembled entries, with a default
16 MiB encoded export budget configurable up to 64 MiB. Exceeding a bound fails explicitly without dropping data
or lineage; these are implementation ceilings, not measured recording-size targets.

The [study data endpoint](#study-data-access) combines these building blocks with
researcher authorization, committed audit and a whole-response byte budget. An
output grant never authorizes returning its entire original custody Bundle or a
supporting QuestionnaireResponse. Internal source addresses are not raw-data access
capabilities. Frozen dataset finalization is not implemented by this route.

`POST /participant/sources/{sourceId}/record-bundles` packs several records with
shared entries into one transport. Each member supplies its original ordered entry
addresses, payload digest and consent targets. Grove validates the graph; the
receiver restores exact canonical record bytes without re-encoding FHIR values and
then applies the same full-validator and atomic admission path. A malformed record
inventory rejects the envelope; individual record failures return ordered problems
alongside accepted siblings' receipts. Transport grouping does not enter custody
identity, and rejected siblings are not retained as accepted bytes. See the
[Bundle wire limits and retry rules](../TroveAPI/README.md#record-bundle-delivery).

After the refusal audits commit, a single submission or batch member carries closure evidence only when all of its exact consent/output targets belong to studies that have closed collection.
That evidence binds the original record bytes, target intent, source and submitting installation.
If open targets provide incomplete coverage, the server refuses admission and sends no closure evidence.

Only an actual byte-limit overflow returns HTTP 413. Interrupted reads and inconsistent
declared lengths return a sanitized HTTP 503; cancellation stops processing. Incomplete
bodies never reach validation or storage. A client retains staged bytes after an uncertain
reply and retries the same event identity, bytes and consent/output intent with bounded backoff.
HTTP 413 requires explicit size-limit handling, not repeated unchanged requests or silent
discard. The [client journal and bounded batch drainer](../TroveAPI/README.md)
implement these retry rules. Native [HealthKit](../TroveAPI/README.md#healthkit-acquisition)
and [SensorKit](../TroveAPI/README.md#sensorkit-acquisition) acquisition stage records under
retained consent authority; physical-device acceptance is recorded separately in
[Collection acceptance](../docs/Collection-Acceptance.md).

The private validator checks the complete pinned Grove FHIR contract before the server
decodes any FHIR models. Its result must match the exact input digest, contract revision,
and operator-configured validator identity. An unavailable or mismatched validator causes
a refusal; there is no structural-only fallback. See the [validator setup](../TroveInfrastructure/validator/).

The receiver supports immutable, single-owner records for the native profiles that
`GET /collection-capabilities` lists (HealthKit quantities and categories, blood pressure,
state of mind, GAD-7 and PHQ-9 assessments, sleep stages, complete workout sessions with
their segments and statistics, audiograms, ECGs, food correlations, clinical documents,
heartbeat-series and workout-route recordings, and the implemented SensorKit outputs) and
for the outputs of approved provider registrations. It also supports questionnaire-derived source graphs and
whole-source-record retractions. A HealthKit ECG is one source record: a waveform Observation with
one lead of millivolt SampledData, one classification, an optional algorithm version and its symptoms status and source
period, plus at most one average heart rate derived from it over exactly its period. The waveform names correlated
symptoms only by output identity; each symptom is its own record with its own requirement. When a present symptoms
status could not be read, the waveform instead carries one member with only the data-absent reason `unknown`; it
names and grants nothing. Revision selection first removes versions
dominated by a higher writer version under the same complete writer-record identity.
It then selects the latest exact `Provenance.recorded`; equal instants use the
bytewise-greater record-version identifier value, then system. Selection preserves
complete output membership and never carries an earlier study grant forward.
Retractions suppress every output version of that source record, including later
arrivals, without reserving unrelated output identities. Because a source record is
shared by all of the participant's studies and installations, a retraction is
admitted only as HealthKit's deletion report: from the authenticated owner, through
an active installation of the participant's HealthKit source. Retractions from any
other repository are refused, and no server process derives one from missing data.
A retraction is a tombstone over retained custody; no event, fact or grant is
removed. `reverse-retraction --event <retraction event ID>` is the operator command
that lifts one tombstone by appending to `clinical_retraction_reversals`, with a
mandatory `clinical.retraction.reversed` audit event. It is idempotent, rewrites no
history, and is not reachable through HTTP. The retraction of a source record has
one identity, so a repeated report of the same deletion replays the retained
receipt and does not suppress a reversed record again. Other clinical profiles
and arbitrary supporting reference shapes are unsupported.
Unsupported input is refused,
even when it is otherwise valid FHIR. A study must explicitly publish the matching collection
requirement; a native HealthKit component alone grants no backend collection permission.

Within one database transaction, the server rechecks source ownership and revocation,
each named consent, and its exact publication's retained measurement scope.
An accepted consent governs measurement time until the participant adopts another
revision, not until a researcher publishes one. Delayed delivery can use that earlier
consent while enrollment and source remain active. Earlier grants do not disappear
on adoption. Every retained clinical output needs policy coverage from a named
consent; only explicitly selected outputs receive a read grant for that study.
The server stores the original event once, node addresses, exact quantity text or
coded values, measurement start/end times, independent study grants, and audit records. Composite foreign keys prevent grants from
crossing participant, study, enrollment, consent, or publication identities.

A requirement may declare `measurementWindow` with the Gregorian calendar, an
explicit IANA time zone (or UTC), an existing `ExportSessionStartDate` strategy,
and an optional exclusive end. For example, `last` with `components: {month: 6}`
uses six calendar months before acceptance, including month-end and daylight-saving
rules; it is not a 180-day interval. An omitted start retains consent-forward
collection. `oldestSample` authorizes all available history; an absolute start and
end define a fixed measurement range. Point measurements must lie inside the half-open
window. An interval record, such as a sleep stage, workout, ECG or native SensorKit session, is included
whole when it overlaps the window; an interval that only touches a boundary is excluded. SensorKit
query batches follow the every-row rule under [Artifact storage](#artifact-storage). The receiver preserves the original
start and end without clipping or changing the source identity. Workout selection includes every segment,
including segments outside the selected window. Partial workout grants and exports are rejected. An ECG's
average heart rate is collected under the ECG requirement and its waveform's interval; partial ECG grants and
exports are rejected in the same way.

Acceptance resolves relative bounds once and stores them atomically in the
append-only consent record. Later uploads and plan reads use those literal bounds,
not the current draft, device time zone or a newly computed lookback. A historical
scope can grant an already retained eligible measurement to another study through
late attribution without copying or uploading the event again. The published
policy archive uses schema version 6 and RFC 3339 dates at API microsecond precision;
unknown or older policy contracts fail explicitly.

The selected scope is included in the retained consent markdown and therefore its
presentation digest and exported document. Collection summaries support
English and German; another requested consent locale fails publication instead of
silently substituting a language. Consent for interval records explains that complete records may
start before or end after the selected window; clinical document consent states which document
time the window refers to. The web editor configures an independent window per requirement
through the shared draft API. The native path retains offline plans and independent
live/backfill cursors per native stream.

For the authenticated owner of an active source, an exact-byte retry with the same study
targets returns the original receipt without adding grants. Revoked sources cannot retry.
A different serialization with identical lossless resource tokens, a changed enrollment
snapshot outside the clinical version, or a re-reported whole-record retraction may
retain additional exact bytes under the same server record ID. Each representation
has its own payload digest, receipt time and node count. New representations require
current collection authority and an atomic audit record, but add no clinical facts,
versions or study grants. Changed clinical tokens, changed content under a retained
snapshot key, or different study targets conflict; late attribution uses its separate
endpoint. The first retraction keeps its lifecycle effect.

Withdrawal makes only that enrollment's grant ineffective; it does not rewrite the
event or another study's decision. The receipt contains
the server record ID, source ID, original producer identifier, SHA-256 of the exact
accepted bytes, normalized target-intent digest, receipt time and node count. It
contains no samples or current study access. Clients must match the source, complete producer
identifier and both digests to their
staged event before retiring it; HTTP success alone does not identify accepted work. No participant
observation-list or general clinical-query endpoint is exposed.

If an upload response is lost, `POST /participant/sources/{sourceId}/event-receipts/lookup`
recovers the original receipt using the complete producer identifier, payload SHA-256
and original consent/output targets. Its JSON body is limited to 1 MiB. Recovery requires
the authenticated source owner and a committed audit disclosure intent; it works
after withdrawal or source revocation without admitting data or restoring access.
An unknown/foreign-owned event or unaccepted payload digest returns 404; a different
consent/output intent returns 409. An unknown digest requires resubmission and validation,
not retirement of staged bytes.
It returns no clinical payload, and an unavailable audit store denies disclosure.

`POST /participant/sources/{sourceId}/events/{eventId}/attributions` adds purposes
without resubmitting or modifying the original event. Supply a durable `commandId`
and explicit `targets`. Each grant independently requires eligible measurement time,
exact consent, source ownership and active enrollment/source. The grant and command
receipt commit with their audit records. Retrying a command returns its original
receipt, even after withdrawal or revocation, without recreating access. Changing
its event or targets conflicts. Adding a grant never makes an older revision current;
current selection occurs before intersecting exact study permissions.

### Ended sleep and workout windows

`POST /participant/enrollments/{enrollmentId}/collection-reconciliations` lets an
installation finish a bounded sweep for sessions that were finalized after the
enrollment ended. The request names the participant's HealthKit source and carries
the installation proof. Under the participant and enrollment locks the server checks
ownership, an active source and installation, and that the enrollment has ended and
is not withdrawn. It then resolves the accepted consent timeline exactly as the
collection plan does and issues one instruction per closed sleep or workout
requirement, plus one for workout routes where that consent accepted them. Other
streams are not eligible. `native_collection_reconciliations`
keeps one row per source, enrollment and exact scope; a repeated request renews the
lease of an unfinished row under the same identity, and
`.../{reconciliationId}/complete` marks it complete idempotently. A completed scope
is never issued again. Both operations record a study-scoped audit event
(`collection.reconciliation.issued`, `collection.reconciliation.completed`).
Issuance grants no upload authority: admission checks every submitted record
against its consent window.

`NATIVE_RECONCILIATION_LEASE_SECONDS` sets the lease, 900 seconds by default. It
must be a positive finite number; an invalid value prevents startup. A lease only
bounds how long one online request authorizes local querying; unfinished work
resumes at its retained position after the next request.

## Tests

```bash
swift test --package-path TroveServer --no-parallel
```

Each test application owns an isolated database and signs synthetic JWTs. The default
SQLite lane needs no Docker services. The PostgreSQL/Timescale lane creates a fresh
database per invocation on the explicitly configured loopback test service; it never
uses deployment credentials. Run the shared `bash scripts/check swift TroveServer`
entry point from the repository root for the same build, test and coverage steps as CI.
Each helper-created application uses one shared event loop and up to two PostgreSQL
data connections plus one setup/cleanup connection. This bounds per-application pools
independently of host CPU count while preserving concurrent transaction tests. The shared
entry point runs suites sequentially; a dedicated test exercises eight isolated
applications concurrently.

The directory tests need the disposable test directory, which
`tools/test-directory/start.sh` starts with a new test authority:

```bash
bash TroveServer/tools/test-directory/start.sh trove-test-directory 16636 16389 /private/tmp/trove-test-directory
TROVE_TEST_DIRECTORY_LDAPS_PORT=16636 TROVE_TEST_DIRECTORY_LDAP_PORT=16389 \
  TROVE_TEST_DIRECTORY_CA_FILE=/private/tmp/trove-test-directory/ca.pem \
  swift test --package-path TroveServer --no-parallel --filter DirectoryLDAPTests
docker rm --force trove-test-directory
```

Client recovery tests connect the real SQLite journal and generated Swift client to
the authenticated router. They lose a partially accepted batch response, withdraw
from one study, optionally revoke the source, and reopen both databases before
receipt recovery. They check exact retained bytes, independent study access, rejected
payload retention and checkpoint-preserving pruning. The normal lane substitutes
only the validator transport; `fullValidatorClientAndReceiverRecovery` requires the
isolated pinned validator setup. Neither lane simulates an OS-process crash or a
mobile collector. Linux test builds require `pkg-config` and `libsqlite3-dev` for
the client journal; the shared entry point checks this before compiling.

### Required full-validator CI lane

The real-store jobs in `swift-package.yml` run the full server suite in shards with the
checksum-pinned offline validator and the separately pinned receiver lifecycle
corpus. `TROVE_REQUIRE_FULL_VALIDATOR=1` requires the nine named clinical test groups
and the three Questionnaire groups to execute; missing or skipped groups fail
verification. The multilingual group validates the shared bilingual fixtures through
the questionnaire route and checks that the validator reports `qg-translation-1` for
translations that repeat the base language or a language. The response group checks a
matching QuestionnaireResponse and four mismatches (questionnaire version, missing
required answer, answer type, language not offered) through the response route. The task response group checks that the structure route accepts the matching response and rejects a duplicated member and an invalid status. The parameterized
receiver group covers all 43 declared sequences, and the retraction group covers
both arrival orders. Deployment binding preserves recorded lexemes and writer
evidence. The pinned IG generator supplies the expected states, including the
identifier tie-break after content-derived keys change. Test-function counts are
not parameter-case counts.

The lane also requires three end-to-end groups. The provider group converts every
advertised structured Withings, Oura and Google Health source with the pinned Grove
converters under a non-example identity root; the validator must admit each record
before projection. The bilingual study scenario publishes a bilingual Questionnaire
with the `trove` CLI, administers it in German and in English to two participants,
collects native heart rate and Withings body weight, and checks that the frozen export
has identical bytes through the CLI, over HTTP and after the application restarts on
the same database and object storage. The hosted candidate group generates a candidate
through a scripted loopback inference provider, applies the reviewed instrument,
publishes the study and accepts a German response to the published bytes.

The lane starts the test directory and requires the directory groups to execute: searches
over LDAPS and StartTLS, the allowed and disclosed fields, filter characters in queries,
and the refusal of a wrong password, of an untrusted certificate and of a certificate for
another host name.

To reproduce with disposable loopback PostgreSQL and S3 services, prepare the
validator context with `--include-lifecycle-corpus`, run its image on an isolated
internal network, and set:

```sh
export TROVE_TEST_POSTGRES_PORT=15432 TROVE_TEST_S3_PORT=18333
export TROVE_TEST_VALIDATOR_ASSETS=/absolute/path/to/context/assets
export TROVE_TEST_LIFECYCLE_CORPUS=/absolute/path/to/context/corpus/Conformance/corpora/receiver-lifecycle
export FHIR_VALIDATOR_URL=http://127.0.0.1:18080/validate
export FHIR_VALIDATOR_IDENTITY=sha256:$(shasum -a 256 TroveInfrastructure/validator/manifest.json | cut -d ' ' -f 1)
swift build --package-path TroveAPI --product trove
export TROVE_TEST_CLI_PATH="$(swift build --package-path TroveAPI --show-bin-path)/trove"
bash TroveServer/tools/test-directory/start.sh trove-test-directory 16636 16389 /private/tmp/trove-test-directory
export TROVE_TEST_DIRECTORY_LDAPS_PORT=16636 TROVE_TEST_DIRECTORY_LDAP_PORT=16389
export TROVE_TEST_DIRECTORY_CA_FILE=/private/tmp/trove-test-directory/ca.pem
TROVE_REQUIRE_FULL_VALIDATOR=1 bash scripts/check swift TroveServer
```

`TROVE_TEST_CLI_PATH` is the absolute path of the `trove` executable built from the
same tree; the bilingual study scenario runs it against the test server.

Use the workflow's pinned service images, loopback bindings and validator resource
restrictions. Each application owns and removes its test database. Retain the
raw logs, Swift Testing XML, validator image identity and both input manifests.
This lane exercises application recreation and durable journal recovery; separate
process-crash, simulator acquisition and physical-device acceptance remain distinct.

## Bruno

Request collections live in `tools/bruno/`, for the [Bruno](https://www.usebruno.com) API client. Select the **Trove** environment to load the variables. The **Researcher** requests sign in to the realm `trove-researchers` through the dashboard client. The **Participant** requests sign in to the realm `trove` with the password grant of the development client `trove-dev-cli`, which only the Compose stack's realm has; enter the participant's password as the secret `participantPassword`. The **Seed** request bootstraps a working dataset: it logs in through Keycloak, fetches groups, creates a study, and adds sample components, passing IDs between requests through post-response scripts.

## Architecture

```
Sources/TroveServer/
├── App/              # Application bootstrap and configuration
├── Modules/          # Feature modules (Study, Component, etc.)
├── Models/           # Fluent database models
├── Migrations/       # Fresh database schema creation
└── Core/             # Shared infrastructure
```

Feature modules use controllers, services, repositories and mappers where those boundaries
are useful. All core repositories use the same authoritative database; multi-record
operations pass an explicit transaction to their repositories and audit writes.

There is no generic FHIR resource upload route, legacy-data import or compatibility schema.


## Task assignment configuration

`TASK_ASSIGNMENT_HORIZON_DAYS` sets how many civil days of task occurrences the server assigns, starting today in the enrollment time zone.
The default is 60, and valid values range from 1 to 366.
An invalid value prevents startup.

## Collection capacity configuration

The server validates capacity environment settings at startup. Record, transport
Bundle, JSON request envelope and batch-count settings are
`COLLECTION_MAX_RECORD_BYTES`, `COLLECTION_MAX_BUNDLE_BYTES`,
`COLLECTION_MAX_ENVELOPE_BYTES` and `COLLECTION_MAX_BATCH_RECORDS`. Defaults are
4 MiB, 4 MiB plus 1 KiB, 6 MiB and 16. Hard ceilings are 16 MiB, 16 MiB plus
1 KiB, 24 MiB and 16. Middleware and admission use the same immutable configuration;
whole-record restoration and validation retain the hard ceiling so lowering a
new-admission budget does not make existing custody unreadable. The private
validator accepts up to 16 MiB per event; a worker change requires its matching
manifest and validator identity. Questionnaire operating limits are separate.

`STUDY_EXPORT_MAX_BUNDLE_BYTES` and `STUDY_EXPORT_MAX_PAGE_BYTES` independently
bound derived serialization and complete encoded pages. Defaults are 16 MiB and
24 MiB; maxima are 64 MiB and 96 MiB. Page budgets must accommodate base64 expansion
and framing. Serialization stops at the configured limit without dropping
outputs or references. `RECORDING_MAX_STORED_BYTES`,
`RECORDING_MAX_SOURCE_BYTES` and `RECORDING_MAX_DOWNLOAD_BYTES` are independent.
No setting authorizes collection, grants study access, or splits a source record.

The [synthetic client backlog run](../TroveAPI/README.md#collection-capacity)
used envelopes up to 4,225,283 bytes and four records per batch. The
default 6 MiB envelope and 16-record batch cover that workload. The
96 MiB recording upload tests above kept server resident growth below
64 MiB on Linux. These exercise journal packing and chunked transfer.
Measure whole-record graph processing and combined compressed-recording
and backlog behavior when selecting larger deployment values.
