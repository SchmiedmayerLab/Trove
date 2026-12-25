<!--
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# Offline FHIR Validation

This worker validates one exchange Bundle against the pinned Grove FHIR contract.
It runs the IG's own profile, graph and identity checks, then the official FHIR Validator against the complete local package closure.
Trove separately authorizes the participant, source, supported output shape, consent and study attribution.

[`manifest.json`](manifest.json) records the exact companion source revision, worker implementation, runtime images, Java validator and package archive checksums.
The worker verifies its own implementation hash before startup.
For a snapshot, `snapshot/<contractRevision>/PROVENANCE.md` records the build inputs, package version, checksums and [upstream attribution](snapshot/NOTICE.md).
Local and CI builds use the same compressed archive bytes.
Each ImplementationGuide resource includes the upstream notices for its contents.

The manifest is the source for the active guide version and revision embedded in Trove's Swift clients and new study publications.
Use `bash scripts/check validator-contract --write` after changing the guide pin.
Run `bash scripts/check validator-contract` to check the generated source.
Previously published policies retain their original contract identity.
Retain supported historical version and revision pairs in `CollectionContract.supportsPolicy` when changing the active pin.
Validate regenerated draft bundles with the pinned worker and publish reissued content as a new study revision.

Run `bash scripts/check validator-pin` to compare the locked Java tool with its
official GitHub release asset. This online check is separate from offline context
preparation and is also required by Repository Standards. A missing or changed
digest fails rather than trusting the tag or a cache hit. Updating the tool does
not itself change the IG exchange contract: review the manifest identity and
repeat the valid/invalid, lifecycle and receiver checks before accepting new bytes.

## Build

To obtain the locked public artifacts, run `python3 TroveInfrastructure/validator/fetch.py --output /private/tmp/trove-validator-artifacts`.
Pass that directory as `--artifacts` below. Downloads and cached files must match
the manifest checksums; fetching never changes the pins. Transfers use bounded
retries and enter the cache only after verification, so interrupted downloads do
not leave a partial cache entry. Docker CI revalidates the manifest-keyed cache
before building application images and waits for the isolated validator's health
check before browser tests.

Prepare from a local Grove FHIR checkout containing the pinned commit. Without `--artifacts`, preparation reads the validator and bootstrap packages from that checkout's `.build/fhir-tools/` and the snapshot guides from Trove. Preparation checks all archives and extracts the pinned source with `git archive`, ignoring working-tree modifications. It makes no network requests and requires a new output directory.

```sh
python3 TroveInfrastructure/validator/prepare.py \
  --grove-fhir /absolute/path/to/grove-fhir \
  --output /private/tmp/trove-validator-build
docker build --tag trove-fhir-validator-runtime:local TroveInfrastructure/validator/runtime
docker build --network=none --tag trove-fhir-validator:local /private/tmp/trove-validator-build
python3 -m unittest discover -s TroveInfrastructure/validator -p test_worker.py
```

The runtime image (`runtime/Dockerfile`) installs pinned Wolfi packages for Python 3.15 and the OpenJDK 21 runtime on a digest-pinned base, and is the only step that uses the network. The validator build then adds the verified assets with `--network=none`; pass `--build-arg RUNTIME_IMAGE=<tag>` to use another runtime tag. No build step resolves FHIR packages online. Keep the prepared context outside the repository; it contains approximately 1.4 GB of tooling and package data.

If the checkout's build outputs have changed, pass
`--artifacts /absolute/path/to/locked-artifacts` to preparation. That directory
contains `validator_cli.jar` and `packages/` with the filenames in the manifest;
an earlier prepared `assets/` directory uses this layout. Every artifact is
verified against the current repository manifest, not an input manifest or cache
metadata. Source still comes from the pinned Git revision. This does not replace
the checkout's cache or change package pins. Download an updated tool separately
and check `validator-pin` before preparing it. Never repin to make changed bytes
pass.

For a published guide set, a manifest with `guideRelease` uses the release tag
for package identity and fetches the named GitHub release assets. For a snapshot,
`guideSnapshot.packageVersion` identifies the FHIR packages and `contractRevision`
selects the companion source and vendored guide directory. Both paths verify every
archive against the manifest and check the complete offline dependency closure.

## Receiver Lifecycle Test Corpus

Pass `--include-lifecycle-corpus` to `prepare.py` to extract the corpus locked by
`lifecycle-corpus.json`. The source checkout must contain both that commit and the
validator manifest's contract commit. Preparation verifies the archive checksum,
extracts it into `corpus/Conformance/corpora/receiver-lifecycle`, and retains its
identity in `corpus/identity.json`. No working-tree fixture or moving branch is used.

This corpus supplies 43 expected revision transition sequences; it does not replace
the separately pinned validator source or guide packages. CI runs each
sequence through the actual validator and receiver. The test adapter verifies
fixture checksums and reproduces the original expectations with the pinned IG
generator before binding fixtures to a synthetic enrollment. It preserves recorded
lexemes and uses that same generator for the identifier tie-break after rebinding. See the [server test setup](../../TroveServer/README.md#required-full-validator-ci-lane).

## Deployment Boundary

Use `compose.yaml` as an overlay for `../docker/docker-compose.yml`. Set `FHIR_VALIDATOR_IMAGE` to the built image's immutable digest and `FHIR_VALIDATOR_IDENTITY` to `sha256:` followed by the manifest's SHA-256. The server must compare the expected identity, contract revision and digest of the exact submitted bytes; it must never learn its expected identity from a response.

At rollout, generate the identity from the manifest in the Trove checkout used
to build the worker. Set it on the server alongside the matching validator image.

```sh
export FHIR_VALIDATOR_IDENTITY="sha256:$(shasum -a 256 TroveInfrastructure/validator/manifest.json | cut -d ' ' -f 1)"
```

Keep study publication paused during cutover. Deploy the matching validator,
server and compatible participant policy readers as one release before enabling
publication of the new revision. Older participant clients that only recognize
the released revision cannot open a snapshot policy. For a fresh installation,
install the matching versions before the first publication. For an existing
installation, complete the reader rollout before issuing new publications.
Readers recognize the recorded version and source revision of historical
policies. New admissions require the active revision and validator identity.

Only the server joins both the normal application network and the internal validation network. The worker has no published port, external network, database credentials, storage credentials or Docker socket. Keep those restrictions when deploying outside Compose. The image runs as an unprivileged user with a read-only filesystem, dropped capabilities, bounded CPU, memory, processes and temporary storage. A writable private copy of the verified package cache prevents cache changes from surviving a container restart.

The worker processes one request at a time, with a two-connection backlog and one reusable official validator engine; the questionnaire-response route replaces the engine with one short-lived validator process for that request. It loads the pinned packages before accepting requests. The engine listens only on loopback inside the container; the worker forwards only raw FHIR bytes to its fixed validation route, without query parameters. Engine administration, package loading and transformation routes are not exposed. No validation results are cached: every event, including a retry, passes both validation layers.

A timeout, dead process or malformed engine response is never an admission result. An interrupted validation returns unavailable and discards its engine; a later request can start a replacement within the same deadline. The worker does not add a process pool, durable queue or general execution API. Measure throughput before increasing concurrency.

### Private terminology inputs

The private terminology draft refuses activation before opening the mount or starting Java. Its activation check requires evidence that the pinned Java server and pair subprocess can reach only the fixed local terminology endpoint and cannot fetch packages or resources externally.

The fixed Java settings set `ignoreDefaultPackageServers` and declare only the loopback TX server. Java loads guides from checksum-verified archives and uses the prepared local package closure. Java 7.0.6 looks up unversioned terminology and extension packages before it loads the explicit guide archives. The package-server setting omits the default registries. Deployment isolation must deny the separate `build.fhir.org` lookup and any other external connection. Validate the exact startup and pair paths, including a missing-package control, before enabling the private worker.

The input contract uses `VALIDATOR_PRIVATE_TERMINOLOGY=1` and a read-only `/run/trove-terminology` mount with `manifest.json`, `Loinc_2.83.db`, `ucum-essence.xml` and the files listed in `serviceInputs`. The deployment manifest has exactly these fields.

- `schemaVersion` is the integer `1`.
- `baseManifestSHA256` is the SHA-256 of the immutable validator asset manifest.
- `loinc` and `ucum` each contain `version` and `sha256`. The editions are `2.83` and `2.2`. The UCUM digest must match the pinned root XML.
- `serviceImage` is the approved terminology image's `sha256:` digest.
- `serviceInputs` maps exactly `service-config.json`, `service-library.yml`, `service-packages.json`, `default-edition-policy.json` and `startup-recipe.json` to the SHA-256 of each file. Use the actual sidecar configuration and library files, package inventory and startup recipe from the deployment. The default-edition policy is `{"unversioned":{"http://loinc.org":"2.83","http://unitsofmeasure.org":"2.2"}}`.

The validator identity in private mode is the SHA-256 of these exact deployment manifest bytes. Provision that identity independently on the Trove server. The worker verifies the mounted data and service input digests, and verifies exact code, system and version on unversioned readiness probes to `http://127.0.0.1:3000/tx/r4`. The deployment must attest the actual sidecar image, package inventory, config mounts and startup recipe, including any isolated working copy derived from the verified input, and enforce the network boundary. The worker supplies fixed Java settings with SSRF protection enabled. Keep private terminology files out of image layers, build contexts and release artifacts. Private-mode official authoring findings carry fixed messages and bounded structural paths. They omit validator prose and terminology displays.

### Receipt exchange validation

`POST /validate/task-observation-exchange` is reserved for the trusted receipt worker. Its caller verifies the published Questionnaire bytes against the receipt and supplies that Questionnaire first and the active Grove exchange Bundle second, using the same exact two-resource collection framing as pair validation. The validator checks that the exchange carries one QuestionnaireResponse naming the supplied canonical and version. The same scoped Java invocation validates both original documents and verifies both file-bound outcomes. A required check left unevaluated prevents admission.

The compact acknowledgement includes `purpose: "task-observation-exchange"`, `valid`, `sha256`, `contractRevision` and `validatorIdentity`. The digest covers the complete framed request. Custody retains its separate digest of the emitted exchange bytes. The route requires private mode.

## Questionnaire Authoring

`POST /validate/questionnaire` validates one Questionnaire against the same pinned
package closure. It requires the Grove Questionnaire profile claim, runs the IG's
`validate_questionnaire` companion rules, then the official validator. It accepts
no caller-selected packages, profiles, terminology servers or executable code.
The existing `/validate` route remains restricted to exchange/retraction Bundles.
Worker validation uses Java's normal URL policy. Use a study-specific synthetic
identifier namespace for worker smoke tests. The guide's `-allow-example-urls true`
option applies only to the separate published-fixture replay.

`POST /validate/questionnaire-response` validates one QuestionnaireResponse against
its exact Questionnaire with the official validator. The body is a collection Bundle
framed exactly as
`{"resourceType":"Bundle","type":"collection","entry":[{"resource":<Questionnaire>},{"resource":<QuestionnaireResponse>}]}`,
with the Grove Questionnaire and the Grove QuestionnaireResponse embedded byte for
byte. The engine's single-resource route cannot resolve a study's Questionnaire, so
the worker writes both documents to a private temporary directory and runs one offline
validator process over them, which resolves the response's canonical against that
Questionnaire only.
The worker stops the reusable engine before starting the pair so the two Java processes never share the memory limit.
After the pair returns attributable outcomes, the reusable engine remains idle and the worker can handle the next pair immediately.
The next single-resource validation starts the reusable engine within its request budget.
After a failed pair or engine startup, the next request that needs the reusable engine attempts recovery within its own validation budget.
The worker handles one request at a time, including health checks.
A pair that runs into its 120-second process timeout can exceed the Compose healthcheck window.
Task admission uses the structure route described below.
The official validator stops without a result on some responses whose answer type contradicts a condition.
The pair route reports `unavailable` for those inputs and callers bound their retries.
The server runs Grove's pair rules itself.

`POST /validate/questionnaire-response-structure` validates one Grove
QuestionnaireResponse without its Questionnaire, with the reusable engine. The server
uses it to admit a participant's task response after it has checked the response
against the exact published Questionnaire with Grove's pair rules. The worker reads
the bytes as strict JSON, requires the Grove QuestionnaireResponse profile claim and
treats every error or fatal issue as invalid, except the engine's report that it
cannot resolve the named Questionnaire. It replies with `valid`, the digest, the
contract revision, the validator identity, an optional `code` (`invalid_json`,
`invalid_fhir` or `validator_unavailable`) and the purpose
`questionnaire-response-structure`, and returns no diagnostics. A check the engine
reports as not run is `validator_unavailable`.

The two authoring routes reply with `status`, the digest of the exact request bytes, the contract
revision, the validator identity, a `purpose` (`questionnaire` or
`questionnaire-response`) and `diagnostics`. Consumers must verify the purpose as
well as the digest, contract revision and configured identity. Each finding has a
`severity` (`error`, `warning` or `information`), a `source` (`fhir` for the official
validator, `grove` for the companion rules, `trove` for the worker's own input
checks), a `rule` (the validator's message identifier, or the issue code when it
has none), the FHIRPath `path` of the element, a `message` and, when the path points
into one standard translation extension, that translation's `language`. Paths inside
the response route's Bundle are reported relative to each resource. Findings are
ordered errors first; at most 100 are returned within 256 KiB, and
`omittedDiagnostics` counts the rest.

The status is `valid` (HTTP 200) when no finding is an error and no official finding
states that a check was skipped, `invalid` (HTTP 422) when any finding is an error,
`incomplete` (HTTP 422) when the official validator reports that it could not resolve
the Questionnaire a response names, an enableWhen condition or a profile the resource
declares or depends on, or could not check slicing cardinality or a code against a
value set binding or answer options (the identifiers are listed as `NOT_EVALUATED` in
`worker.py`), and `unavailable` (HTTP 503) when the official
validator gave no trustworthy result. A companion-rule error stays `invalid` even when
the engine is unavailable. A code from a code system outside the offline package set
is reported as information unless a value set check depends on it. Findings can quote submitted content; the worker never
logs them, and only the server receives them.

These routes use the same bounds and unavailable semantics below. For offline
synthetic checks, use `--stdin --questionnaire`, `--stdin --questionnaire-response` or
`--stdin --questionnaire-response-structure`.
IG validity does not establish that a study client can execute every retained
feature: the server must separately check its supported execution capabilities
before publication. Exact original bytes, not a rewritten or simplified resource,
are validated. Run `smoke.py` with `--questionnaire` and a synthetic IG-conformant
Questionnaire fixture to exercise these routes, including official rejection with
findings, timeout recovery, CLI framing and private-network HTTP. Add `--response`
with a synthetic QuestionnaireResponse that answers the fixture to check a matching
pair and an unresolved questionnaire version. Run the existing exchange smoke separately; a Questionnaire
result does not replace exchange-admission evidence.

## Request and Result

`POST /validate` accepts `application/fhir+json` with one exact `Content-Length`, at most 16 MiB. The application enforces its independently configured event-admission budget before calling the validator. Chunked or ambiguous framing is rejected. UTF-8, JSON member uniqueness, nesting depth (64), Unicode and finite numeric representations are checked before any FHIR decoding. Header/body reading has a ten-second deadline. The official validator has a 120-second deadline, bounded heap and output, `-tx n/a`, and `-no-http-access`. No request content or process output is logged or returned, and the exchange route returns no FHIR diagnostics.

The exchange route's response is smaller than 2 KiB:

```json
{
  "valid": true,
  "sha256": "<digest of the exact request bytes>",
  "contractRevision": "<companion source revision from manifest.json>",
  "validatorIdentity": "sha256:<manifest digest>"
}
```

HTTP 200 means both validation layers passed and the official outcome belongs to this input. HTTP 422 returns `valid: false` and a coarse `invalid_json` or `invalid_fhir` code. Missing, malformed, oversized or unsuccessful engine results return HTTP 503 (`validator_unavailable`). Framing errors return 400, 413 or 415. A connection failure, timeout, unexpected response or mismatched digest is never an admission result.
`GET /health` reports readiness when the initialized engine is alive or is intentionally idle after a completed pair.
The real valid and invalid fixture smoke tests exercise the validation routes.

`--stdin` runs the identical operation without HTTP, suitable for a `docker run --network none` verification. Exit codes are 0 for valid, 1 for invalid and 2 for unavailable. Run only synthetic fixtures in diagnostic tooling. `rekey_fixture.py` is a test-only producer: it calls the pinned IG identity helpers to bind a synthetic fixture to a real test source registration. It does not attest validation or bypass the worker.

Run the actual image smoke check with a fully valid synthetic fixture and the reviewed manifest identity:

```sh
python3 TroveInfrastructure/validator/smoke.py \
  --image trove-fhir-validator:local \
  --fixture /absolute/path/to/synthetic-event.json \
  --expected-identity sha256:<manifest-digest>
```

The smoke check tests the CLI with networking disabled, then HTTP through a temporary internal network without publishing a port. It checks valid input, duplicate JSON members, an Observation missing its required status (an official FHIR validation failure), and valid input again on the same engine. It also rejects attempts to access engine administration routes. A separate offline check suspends a real engine to force a validation timeout, verifies an unavailable response, then verifies recovery after timeout and process termination. It removes only its own containers and network, including after failures. The package cache and built image remain available for subsequent verification.

## Backend Process Restart Check

On macOS, run the complete one-event/two-studies checkpoint with a compiled native server, Python 3.12 or later, JDK 21, Docker, and the prepared context above. The Keycloak 26.8.3 archive must match the checksum checked by the script. Cache the script's digest-pinned PostgreSQL/Timescale and SeaweedFS images first; this harness does not build or update dependencies.

```sh
python3 TroveInfrastructure/validator/verify_process_restart.py \
  --binary /absolute/path/to/TroveServer/.build/debug/TroveServer \
  --assets /private/tmp/trove-validator-build/assets \
  --image trove-fhir-validator:local \
  --keycloak-archive /absolute/path/to/keycloak-26.8.3.tar.gz \
  --java-home /absolute/path/to/jdk-21/Contents/Home
```

The harness owns fresh PostgreSQL and S3 containers, a restricted runtime database role, Keycloak, an offline worker, a fixed-destination loopback relay, and two successive backend processes. It uses ports 58032, 58033, 58080, 58081, 58180 and 59000 by default and refuses occupied ports. It never uses an existing application database or a test authentication bypass.

On a memory-constrained verification host, `--validator-container <name>` may reuse an already healthy stateless test worker. The harness requires the exact selected image, a read-only container with no published ports, and one internal network. It records the existing container/image/network identities and creates its own relay; cleanup never stops that worker or removes its network. All authentication, database, storage and backend processes remain fresh. This mode does not establish cold validator startup behavior; use the separate image smoke check for that evidence. Memory sampling starts before validator readiness, and an owned worker that exits during startup fails immediately with its exit/OOM state recorded in `summary.json`.

Through authenticated REST, it publishes two studies, accepts exact-presentation consent, and registers two independent installations for one participant's HealthKit source. Both recover the same server-managed identity key and complete source context. The fixture tool receives recovery material through stdin; it never receives secrets as command-line arguments. The test uses synthetic records, not acquired HealthKit samples.

The harness provisions a private keyring once outside the retained evidence directory and reuses it across both backend processes. It admits one fully validated record, adds the second study's grant through a separate attribution command, and retains an additional byte representation with its own receipt. It checks exact retries, rejects changed target intent, withdraws from only one study, and revokes one installation without revoking the other. A separate SensorKit source is already revoked before process replacement.

After starting a different backend process, it recovers the same identity material and reproduces the same synthetic record bytes. The remaining checks cover retained source and installation revocations, unchanged original and representation receipts, the complete node index, one point, two grants, five admission/grant/attribution audit records, independent effective study access, and both retained consent PDFs. Cleanup removes the private keyring as well as the owned stack. This establishes neither physical-device acquisition nor independent conversions made by two real devices.

The printed evidence directory contains logs and `summary.json` with binary/image identities, backend process IDs, elapsed time, and sampled backend RSS and worker memory. These samples are not an exact peak or a throughput benchmark. The run has a 30-minute deadline and removes only its owned processes, containers, temporary volumes and network, including on failure. Synthetic evidence, the copied binary and Keycloak directory remain locally; no credentials or clinical payloads are published.

## HealthKit Acquisition Check

`verify_healthkit_acquisition.py` uses the same disposable backend stack, but
collects a synthetic 73 bpm sample through Health on a newly created iOS simulator.
It requires Xcode, an installed iOS runtime, and `xcbeautify` in addition to the
backend-check prerequisites. Run from the repository root:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 TroveInfrastructure/validator/verify_healthkit_acquisition.py \
  --binary /absolute/path/to/TroveServer/.build/debug/TroveServer \
  --assets /private/tmp/trove-validator-build/assets \
  --image trove-fhir-validator:local \
  --keycloak-archive /absolute/path/to/keycloak-26.8.3.tar.gz \
  --java-home /absolute/path/to/jdk-21/Contents/Home \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-27-2
```

Select an installed runtime explicitly. Optional `--workspace` and `--derived-data`
arguments support a local development workspace and a reusable build cache; a
local dependency override is not evidence that published dependencies integrate.
The UI fixture requires free ports 8080 and 8180; the other stack ports retain
the backend-check defaults. It refuses occupied ports and never reuses a personal
simulator. Both studies and their consents are created through authenticated REST
before the UI flow starts.

Only the acquisition UI test runs. It signs in, registers the device, grants
Health access, creates the sample and syncs before and after app relaunch. The
host then checks one retained event and point, two grants and the corresponding
audit records. A separate backend restart must preserve the exact event bytes;
withdrawal from one study must leave the other study's authorization intact.
A displayed successful sync is insufficient: zero samples, duplicate custody,
skipped tests and incomplete cleanup all fail the verifier.

The evidence directory retains raw Xcode output, formatted output, the `.xcresult`
bundle with screenshots, and `summary.json`. Only the owned simulator and stack
resources are removed, including on failure. This checks foreground acquisition
on a simulator, not background delivery or physical-device behavior. The fixture
can wait until the next minute because Health's manual entry has minute precision
and the sample must be collected after consent.

## Signing-Key Rotation Check

`verify_key_rotation.py` takes the same arguments as the backend-restart check.
It creates its own Keycloak realm and uses the normal server binary and key-cache
settings. It never changes an existing realm or exports private signing keys.

The verifier creates higher-priority RS256 providers, checks new tokens without
restarting Trove, then removes the exact old provider and confirms that a
successful JWKS refresh replaces rather than merges trust. A retained published
key must still work. Finally, it stops only its owned Keycloak process: cached
trust must work while valid, then return HTTP 503 within the normal five-minute
cache lifetime. Fixture tokens outlive that interval to distinguish key-cache
expiry from token expiry. This takes several minutes; no test clock or shorter
production timeout is substituted. Unexpected statuses fail immediately; only
the expected cooldown or unexpired-cache response may be polled.

An unannounced new key can receive HTTP 401 during the 30-second refresh cooldown;
this verifier measures that interval rather than claiming zero-downtime rollover.
Publish a replacement as enabled but passive before activating it when scheduling
a rollover, and allow the five-minute cache lifetime for consumers to see it.

This tests bounded trust refresh, not immediate per-user/session revocation,
emergency key invalidation across a deployment or identity-provider recovery.
For key compromise, a process with a still-valid cached key can accept signatures
until refresh or cache expiry; remove trust at the identity provider and recycle
serving instances if immediate invalidation is required. Do not describe token
logout or removal from JWKS as an instantaneous push to every backend.

See the [Keycloak rotation guide](https://www.keycloak.org/docs/latest/server_admin/#rotating-keys)
and [component administration API](https://www.keycloak.org/docs-api/latest/rest-api/index.html#_components_resource).

## Backup and Restore Check

`verify_backup_restore.py` extends the same authenticated checkpoint. It stops the
backend after withdrawal from one study, captures a logical database backup and
all objects in the owned bucket, then stops both original stores. Replacement
containers start with empty storage. The harness verifies every public-table row
digest, object key/body/content type/metadata and canonical runtime permissions
before it starts the replacement backend. The original receipt, withdrawal,
source-revocation and consent-PDF checks then run against the restored stores.
After the backup, the harness disables the original runtime login, refuses any
remaining runtime session and requires the original rows to match the backup, so
no write was missed. Untracked sessions are not forcibly terminated.
Object restoration also runs with the runtime role absent. The complete restored
inventory, bytes, content types and metadata must pass before that role is
provisioned; an object-store failure cannot leave an early application login.

A separate source is revoked before the snapshot is taken. After restore, owner
lookup, registration retry and repeated revocation must return the same source
and revocation timestamp. Event admission must fail at the revocation check, and
exactly one revocation audit must remain. The original active source is still
used for receipt retries and a new post-restore revocation, so these are distinct
checks. They cover revocations present in the backup. A restore loses the changes
made after its recovery point.

Before restoring objects, the harness queries the recovered application database
for the retained artifact registry and accepted domain references. It derives
object keys using the case-sensitive `ArtifactReference.key` convention, checks
owner and study/source custody, and compares the required bytes, SHA-256 and
content type against the backup manifest. The only additional objects permitted
in this synthetic fixture are the known interrupted writes. The full object
readback checks still compare the actual restored objects to the manifest.

The native PostgreSQL artifact-query fixture exercises the production SQL against
a disposable database populated with synthetic consent, publication, confirmed
task and recording evidence. It mirrors the relevant migration columns and types
and can seed inconsistent states to verify refusals. The full logical restore
harness above runs against application migrations. To execute the small native
query fixture with installed PostgreSQL 18.7 binaries, use:

```sh
TROVE_RECOVERY_POSTGRES_BIN=/absolute/path/to/postgresql/bin \
  python3 -B -m unittest discover -s TroveInfrastructure/tools/tests -p test_recovery_artifact_sql.py -v
```

The host fixture starts its own Unix-socket-only database in a temporary
directory. Alternatively, use the same digest-pinned, locally cached PostgreSQL
18.7 / TimescaleDB image as the process-restart fixture:

```sh
TROVE_RECOVERY_POSTGRES_DOCKER=1 \
  python3 -B -m unittest discover -s TroveInfrastructure/tools/tests -p test_recovery_artifact_sql.py -v
```

Choose one mode. The Docker fixture requires a local Unix Docker endpoint and
refuses a missing image without pulling. It runs a uniquely named, automatically
removed container with networking disabled, a read-only root filesystem and
private temporary files and database socket. It checks PostgreSQL 18.7 before
loading data, bounds the container lifetime to ten minutes with a ten-second
termination grace, and removes the exact owned container when the tests finish.
Without either explicit mode, the native cases are skipped.

The same fixture includes four interrupted artifact records: a PUT that never
completed, an uploaded but unverified object, a verified but unaccepted object,
and a deletion followed by a late PUT. After exact restoration, the restricted
runtime's `cleanup-artifacts` command must delete only abandoned objects, retain
their recovery locators and commit one cleanup audit for each record it moves into
the discarding state. The first sweep schedules the final deletion of the three new
records and retires the record that was already deleted. A second sweep removes a
simulated late PUT and retires all four; only the synthetic records are made due
again, as the restore procedure does after restoring artifacts.
Both publications and both accepted consent PDFs must remain byte-for-byte intact
through both sweeps. No application serving resumes until these checks pass.

Install the optional SDK in a dedicated virtual environment; the worker image and
ordinary tooling tests do not depend on it:

```sh
python3 -m venv /private/tmp/trove-recovery-tools
/private/tmp/trove-recovery-tools/bin/python -m pip install --require-hashes \
  -r TroveInfrastructure/validator/recovery-requirements.txt
/private/tmp/trove-recovery-tools/bin/python TroveInfrastructure/validator/verify_backup_restore.py \
  --binary /absolute/path/to/TroveServer/.build/debug/TroveServer \
  --assets /private/tmp/trove-validator-build/assets \
  --image trove-fhir-validator:local \
  --keycloak-archive /absolute/path/to/keycloak-26.8.3.tar.gz \
  --java-home /absolute/path/to/jdk-21/Contents/Home
```

The dump uses matching PostgreSQL/Timescale versions and the documented
[`timescaledb_pre_restore` / `timescaledb_post_restore` sequence](https://github.com/timescale/docs/blob/latest/self-hosted/backup-and-restore/logical-backup.md).
Restore is serial and stops at its first error. Owner/ACL restoration is disabled;
the existing reviewed operator script reapplies runtime permissions. Missing,
oversized or checksum-mismatched backups do not resume serving. The fixture is
bounded to a 64 MiB dump and sixteen objects of at most 4 MiB each. Backups remain
in the private local evidence directory; cleanup removes only the owned services.

This proves **quiescent synthetic recovery**, not a production backup strategy.
The same Keycloak service remains running, and no application writes follow the
backup. The check does not cover identity provider recovery, external side effects,
point-in-time recovery, encrypted backup retention or production RPO/RTO. A real
restore loses every change made after its recovery point, including revocations and
deletions, so the lost window is recorded, every session and token is ended and
recorded sign-in disables are applied again. The service stays closed until the
restored data is reconciled.

### Synthetic database observations

Both restore fixtures run `database_evidence.sql` in one read-only, repeatable-read
transaction per database. Each observation records the PostgreSQL system identifier,
database and public schema names and OIDs, role attributes, memberships and grants
as catalog counts and digests, and public table counts and digests. PostgreSQL
hashes each JSONB row as UTF-8, sorts the fixed-width SHA-256 hashes including
duplicates, then hashes their concatenation. Only aggregates and identifiers leave
the database. The logical fixture requires token-bearing tables to be empty.
The logical fixture compares table digests and a schema digest across fresh
clusters and provisions permissions separately. The schema digest covers public
tables with their persistence and storage options, columns and defaults,
constraints, indexes, views, triggers and their enablement, row security and
policies, public routines and trigger functions. It uses names and definitions to
compare objects across clusters with different OIDs. A database with a sequence
in the public schema is refused, because no digest covers its value.
The physical fixture checks expected rows, change history, effective grants,
role restrictions and the application hypertable within each observation. It
compares the complete observation at the named target and checks that disabling
a history trigger changes only the schema digest.

The bounds are 256 tables, 100,000 rows per table, 16,384 catalog entries and
60 seconds per observation. Exceeding a bound fails the check. The two independent
transactions rely on the fixture's stopped writers. They cannot establish a shared
fence for a live Trove and Keycloak pair.

### Paired physical restore and reconcile

`verify_paired_physical_restore.py` has two parts. The first is offline and exercises
native PostgreSQL base backup and archived WAL recovery using two independently
initialized synthetic clusters.
The application database has participant/study grants and a TimescaleDB
measurement hypertable. The realm-like database has account/team memberships.
Both include synthetic PostgreSQL role identities and grants.

Run from the repository root with the pinned PostgreSQL 18.7 / TimescaleDB
2.32.3 Apache image already cached locally. The runner requires a local Unix
Docker socket and uses an empty temporary Docker client configuration. Its
900-second execution timeout is followed by bounded cleanup attempts against
the exact container identity. This container has no network or image pull, a
read-only root filesystem and a 768 MiB temporary filesystem. It uses private
Unix sockets, has no host mounts
or external service dependencies and creates no application login.

```sh
python3 -B -m unittest discover -s TroveInfrastructure/validator -p test_paired_physical_restore.py -v
python3 -B TroveInfrastructure/validator/verify_paired_physical_restore.py \
  --binary /absolute/path/to/TroveServer/.build/debug/TroveServer
```

Retain the command's stdout, stderr, and exit status in the local evidence
record. The physical check validates each `pg_basebackup` manifest with
`pg_verifybackup`, commits changes after the base backups, and records a named
restore point and a later change in separate archived WAL segments for
each cluster. Both sources are stopped and removed before either clone starts.
Native recovery must read the target WAL from the archive, pause on timeline 1
at the exact recorded replay LSN, and retain each original system identifier.
The identifiers must differ across the pair. The fixture compares target and
clone rows, database and role identifiers, memberships, ACLs and effective
privileges, including the synthetic measurements and the change history. Both
clones must match their target and lack the later change. Neither clone is
promoted.

The second part runs the server's own commands against a restored database. It
uses the native server build that the backup check uses, and a second container of the same
image with a database port on the local host. The server migrates an empty database as the
login that owns the tables. After a base backup the fixture adds a queued, an extracting,
an extracted and an applied authoring job, an open and a measured inference request, an open
connection check, and the generation and audit event of an earlier restore. It then removes the
source, recovers a clone to the end of the archive and promotes it. The restored
rows must match the source, and `migrate --yes` must not change them.

`restore reconcile` with a new generation must erase the three jobs that are not applied, settle both open
reservations as uncertain and record one audit event for each job and one for the run, which names a
synthetic operator session and record digests. PostgreSQL's
transaction and command numbers must show that one transaction wrote these changes and that
the generation came last. The applied job, the measured request, the earlier audit event and every
other table must stay the same. A second run must change nothing. The fixture does not start a
server on the restored database.

A successful run establishes paired named-target recovery and the reconcile of one restored
server database in this local fixture.
Production archive capture and retention, real Keycloak recovery, object
restoration and operational recovery objectives require separate evidence.

### Offline Keycloak realm physical restore

This separate fixture uses the pinned deployment Keycloak 26.8.3 image and
PostgreSQL 18.7 image above. Cache both exact images locally before running it.
It creates a synthetic realm, user, direct realm role and login session using
Keycloak's administration CLI and token endpoint. Both containers share a
network namespace with only loopback, without published ports or external
services. A local Unix Docker socket and Python 3 are required. Run it with the
shared heavy-build lock and sufficient disk and memory headroom.

```sh
python3 -B -m unittest discover -s TroveInfrastructure/validator -p test_realm_physical_restore.py -v
python3 -B TroveInfrastructure/validator/verify_realm_physical_restore.py
```

The fixture verifies the native base backup, archives an exact named target
and a later revocation in separate WAL segments, and observes aggregate counts
and fingerprints of the synthetic identity, enabled state, role, direct role
mapping, online user session and corresponding online `fixture-login` client
session. The fixture checks the granted role in the access token issued by the
private Keycloak token endpoint with the OpenID and profile scopes. It checks
the opaque token subject against the independently observed user ID fingerprint,
then checks its opaque session identifier against both native session columns'
character limits. Any reported session fields must agree byte for byte. The
exact UTF-8 digest must match the independent online user-session and client-session
fingerprints. The access token and token response are inspected only in memory; diagnostics identify
failed fields without including their values.
After the target it logs out and verifies that the user remains enabled and the
role remains granted while both session records disappear. An independent
count of records for the unchanged fixture client must also be zero, even if
the user-session row was removed first. Only then does the fixture remove the
role and disable the user. It stops and removes Keycloak before restoring the
physical database on a private Unix socket with replay paused at the target.
The restored observation must match the target and lack the later role removal and
disabled user. No Keycloak process serves the restored database. Only the pinned
image identities, validated recovery marker and aggregate evidence are emitted.
Each run removes its own containers, including on failure or interruption. Both
containers have a 30-minute independent lifetime limit, including if the launcher
terminates abruptly. The fixture stores its database and WAL in a disposable
tmpfs.

The observation covers one synthetic direct realm role and its online user and client session.
It does not validate effective composite/client roles, groups, federation,
Stanford sign-in, token revocation at downstream services, production archive
retention, paired application data, or a reconciled release. The offline unit
checks validate the comparison and orchestration; a successful real-image run
is required to qualify the provider schema and recovery behavior.
