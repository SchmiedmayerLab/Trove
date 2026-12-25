<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# Study CLI

The `trove` executable uses the generated Swift API client. It supports signing
in, reading a draft, creating and editing a study, importing, exporting and
validating a multilingual questionnaire component, validating a draft into a
publication candidate, explicitly publishing that candidate, and granting and
revoking scoped draft access for a registered client.
Researchers with clinical data access can also retrieve study measurement pages,
participant status pages and omitted-record summaries and download authorized
recordings. Principal investigators with clinical data access can create and
download frozen study exports.
It does not provide participant access.

Build with `swift build --package-path TroveAPI --product trove`. Use `trove --help`
and each command's `--help` for arguments. The server URL must include the API
version path. Except for recording and export downloads, output is one typed JSON
document on standard output; `trove questionnaire export` writes the stored FHIR
resource itself, and `trove inference disable` and `trove inference revoke`
succeed without output. Errors go to
standard error and exit nonzero without printing credentials or server response
text; a refusal's validation findings are included.

Run from SwiftPM's product directory with its adjacent resource bundles. Copying
only the executable can omit resources required by its dependencies. There is no
distributable CLI package or installer.

## Authentication

On macOS, sign in once per API server:

```sh
trove login --server https://research.example/api/v0 --issuer https://auth.example/realms/trove
```

`trove login` uses the identity provider's authorization code flow with S256
PKCE and the registered public client `trove-cli`. It reads the issuer's OpenID
Connect discovery document and accepts it only when the document names the same
issuer and every endpoint shares the issuer's origin. It then listens on
`127.0.0.1:8765` for the registered callback
`http://127.0.0.1:8765/oauth/callback`, prints the sign-in URL to standard error
and opens it in the browser (`--no-browser` only prints it). A callback with an
error, a missing code or a state that does not belong to this sign-in ends the
login without storing anything; other paths on the port are ignored. The wait
ends after five minutes. Sign-in requires an interactive terminal; a noninteractive
run fails instead of waiting for a browser. The client has no client secret, and
the code verifier never leaves the CLI except in the token request.

The access and refresh tokens are stored in the user's default macOS keychain
as one generic-password item per API server and client (service `Trove CLI`).
Access follows the keychain's lock settings and the item's access controls.
Tokens are never written to files, arguments or output. The command prints a
JSON summary with the server, client, issuer and expiry times, without tokens.
Signing in again replaces the stored item. The CLI revokes the previous
refresh token when the two credentials name different Keycloak sessions.
The summary reports `previousRevocation: confirmed` if the revocation
succeeds and `incomplete` if revocation failed or the credentials may
share a session. An unreadable sign-in is replaced by `trove login`
and removed by `trove logout`; other commands report it without contacting the
identity provider. After rebuilding `trove`, macOS can ask once whether the new
executable may read the stored item.

Refresh, login and logout of one sign-in hold a per-sign-in lock file in
`~/Library/Application Support/Trove`, so concurrent commands send a refresh
token at most once and use the tokens the previous command stored. The lock
files contain no data.

Later commands for the same `--server` use the stored sign-in when neither
`--token-file` nor `--token-stdin` is given. Tokens are sent only to that exact
API base URL. An access token that expires within 60 seconds is refreshed first,
and the rotated tokens replace the stored ones. When the identity provider
returns `invalid_grant` for the refresh token, or the token has expired, the stored sign-in is removed and
the command asks for a new `trove login`. When the identity provider cannot be
reached, the sign-in is kept and the command fails without contacting the API.

`trove logout --server <url>` revokes the stored refresh token at the identity
provider, which ends that session, and removes the Keychain item. The item is
removed even when revocation fails; the command then exits 1 and the refresh
token stays valid at the identity provider until it expires.

Linux has no supported secure credential store for the CLI, so `trove login` and
`trove logout` fail there and nothing is persisted. On Linux, and for automation
on macOS, supply an already-issued access token through
`--token-file /protected/access-token` or `--token-stdin` with a pipe from a
credential provider. An explicit token option always takes precedence over a
stored sign-in. Do not place a token in command arguments or environment
variables. Credential files must be regular, owned by the current user, and
unreadable by other users (for example mode `0600`). On macOS, a file with an
access control list is rejected, and so is a file on a volume that cannot report
access control lists. Symlinks, terminal input,
oversized credentials and header-control characters are rejected. These tokens
are held only for the command and are not renewed.

HTTPS is required. Local development can opt into
`--allow-insecure-loopback --server http://127.0.0.1:8080/api/v0`; for
`trove login`, the same option also accepts an HTTP issuer on `localhost`, for
example `--issuer http://localhost:8180/realms/trove` in the Dev Stack.
HTTP redirects are never followed, including same-origin redirects, both for the
API and for the identity provider.

## Delegations

A delegation lets the registered public client `trove-draft-editor` work on one
study draft as you, for at most 24 hours. Grants are managed with an interactive
researcher sign-in; a delegated client cannot create, list or revoke them.

```sh
trove delegation create --server <url> --study <study-id> --client trove-draft-editor --preset editStudyDraft --expires-in-minutes 60
trove delegation list --server <url> --study <study-id> --limit 50
trove delegation revoke --server <url> --study <study-id> <delegation-id>
```

| Preset | Allowed operations |
|---|---|
| `inspectStudy` | `inspect`: read the draft and its components. |
| `editStudyDraft` | `inspect`, `edit`: change the draft and its components, `validate`: run draft and questionnaire validation. |

No preset publishes, reads participant data or audit events, exports, manages
invitations or credentials, or delegates further. Each grant in the output lists
its `operations`, `expiresAt` and, once revoked, `revokedAt`. The grant ID is not
a credential. Lists are newest first; `--before <nextBefore>` continues a page.
Study administrators see every grant of the study, other researchers only their
own. A repeated revocation returns the original revocation time; data already
delivered is not retracted. Revocation ends every authoring job the delegated
client started whose candidate was not applied: the job records the status
`revoked`, drops its retained source content and runs no further step.

The delegated client signs in as the same researcher with
`trove login --draft-editor --server <url> --issuer <issuer>`, which stores a
separate Keychain item for `trove-draft-editor`. Draft commands given
`--delegation <delegation-id>` use that sign-in:

```sh
trove study get <study-id> --server <url> --delegation <delegation-id>
```

The server checks the persisted grant, the token's client and subject, and the
researcher's current identity-provider authority for every delegated operation,
and records both the delegated client and the researcher who granted access in
the audit record. Study creation, publication and delegation management do not
accept `--delegation`.

## Study Data

`trove study data <study-id>` uses the same connection and credential options.
It requires interactive researcher authority, membership in the study's group,
and that group's explicit `data-reader` capability. Draft delegation and
administrator membership alone do not authorize clinical data.

The command returns one `StudyDataPage` JSON document. `--limit` selects 1–100
outputs (default 20); `--before <nextBefore>` continues the returned page in the
same study and version view. `--history` includes superseded versions, marked
`isCurrent: false`; they must not be counted as additional measurements. Current
versions are the default. The CLI does not automatically fetch or accumulate all
pages. Start again from the first page after changed eligibility or to see newly
attributed historical data. These live pages are not frozen final datasets.

Each record contains a derived study-specific FHIR collection Bundle in
`bundleBase64`. Decode Base64 directly to bytes when saving a Bundle; parsing and
rewriting FHIR numbers with ordinary JSON tools can lose precision. The returned
Bundles preserve authorized source facts and derivation Provenance, but are not
the original custody Bundles. Store command output as study data in an approved
location. A `503` may require a smaller `--limit`; `400` or `409` on continuation
may require restarting. Failed requests produce no page on standard output.

## Omitted Records

`trove study omissions <study-id>` uses the same connection, credentials and
`data-reader` requirement as `trove study data`. It returns one
`StudyOmissionPage` JSON document: `total` omitted source records, `counts` by
stream, kind and reason code, and up to `--limit` entries (1–100, default 50),
newest first. `--before <nextBefore>` continues with older entries.

An entry names the source record by its native identity in its repository, its
stream, its measured interval and the registered reasons. It never contains the
record's clinical content. `record-refused` means collection skipped the record;
`fields-omitted` means the record is in the study data without some of its
fields. Entries of a withdrawn enrollment are excluded, like its data.

## Participant Status

`trove study participants <study-id>` uses the same connection, credentials and
`data-reader` requirement as `trove study data`. It returns one
`StudyParticipantStatusPage` JSON document with up to `--limit` enrollments
(1–25, default 10) in enrollment ID order; `--after <nextAfter>` continues the
same study. Each page is calculated live at `computedAt` and audited.

Task counts cover the enrollment's materialized assignments. `completedDue` over
`due` is the adherence ratio: `due` keeps missed, failed and open work and leaves
out excused and cancelled work. `completedOnTime` and `completedLate` separate
completions accepted before and after their cutoff, and `watermark` and
`computedThrough` identify the task stream version and time of the counts.

Each collection entry is one expected data window of the adopted consent. Its
`state` describes delivery to the study: `notExpected`, `noDataYet`, `delayed`,
`knownFailure` with a `failure` reason, `delivered` or `unknown`. Missing data and
unknown sources are never reported as non-adherence. Withdrawn enrollments carry
no details.

## Recording Downloads

`trove study recording <study-id> <grant-id> --output recording.csv` uses the same
connection and credential options. Take both IDs from the `DocumentReference`
attachment URL in the derived study Bundle. Use `--history` if that URL selects
`versions=history`; the default selects current versions. The grant ID is not a
credential. The server independently verifies current researcher and study access
for every download and audits the release.

The output contains the original bytes described by the attachment, including
when the server stores a compressed representation. The CLI requests identity HTTP
encoding and rejects an encoded response before saving any output bytes. Binary HTTP transport
preserves the source bytes of every format. The required original-media header must
name a media type registered for the recording's format; a `source-file` attachment
names the type its source declared. JSON values and version parameters
are not decoded or rewritten. Downloads stream with
backpressure on macOS and Linux into a private temporary file in the destination
directory. On macOS, inherited extended ACLs on staging storage are rejected
before requesting or writing recording data. Successful completion publishes an
owner-only file atomically without
replacing existing files or symlinks. The destination filesystem must support
hard links for this exclusive publication. The server-provided filename is never
used.
Failures and task cancellation discard private staging storage and publish no
partial output. An ungraceful process termination can leave a private
`.trove-recording-*` directory, which the owner may remove after the process exits.

`--max-bytes` sets the accepted file limit (default 512 MiB, maximum 2147483647).
Advertised oversized responses are rejected before body consumption; unknown-size
responses stop when they cross the limit. Network buffering can receive some
additional in-flight bytes, but no oversized file is published. Response headers have a ten-minute deadline; the connection timeout is 30 seconds
and an idle response times out after 60 seconds. Existing output paths and unavailable output
directories fail before networking. Recording downloads produce no standard
output. Save recordings only in an approved study-data location.

## Reviewed Writes

1. Run `trove study get <study-id>` with the connection and credential options.
2. Prepare a `StudyPatchInput` JSON file and retain the returned `draftRevision`.
3. Run `trove study edit <study-id> --file edit.json --revision <draft-revision>`.
4. Read the draft again after successful edits. Component writes share the same
   study revision. A `412` requires review, not replacing the revision and blindly
   replaying the same edit.

`trove study create --group <group-id> --file create.json` accepts
`StudyCreateInput`, for example
`{"title":"Example Study","sourceLanguage":"en","icon":"heart"}`. Study details
in a `StudyPatchInput` name their source language and are keyed by BCP 47
language tag, for example
`{"details":{"sourceLanguage":"en","content":{"en":{"title":"Example Study"},"de":{"title":"Beispielstudie"}}}}`.

A questionnaire is one FHIR Questionnaire JSON file holding every language:
`Questionnaire.language` names the base language, and standard `translation`
extensions carry the others.
`trove questionnaire import --study <study-id> --revision <draft-revision> --file questionnaire.json --name "Wellbeing"`
accepts that raw UTF-8 file without a byte order mark. The CLI checks the resource type and wraps its
original text in the typed component input; it does not rewrite resource IDs,
profiles, translations or whitespace. The server assigns the separate component
ID and returns it with the base and translation languages it finds.
Repeat `--administration-language` to choose the languages participants may use.
Without that option, a new component admits its base language and a replacement
keeps the component's existing administration languages.
`trove questionnaire export --study <study-id> --component <component-id> > questionnaire.json`
writes the stored resource to standard output byte for byte, without a trailing
newline, so an export of an imported file is identical to it. Full validation and
supported questionnaire execution rules remain server-owned.

## Schedules

`trove study schedule list <study-id> --component <component-id>` prints a
component's schedules.
`trove study schedule add <study-id> --component <component-id> --revision <draft-revision> --file schedule.json`
and `trove study schedule replace <study-id> --component <component-id> --schedule <schedule-id> --revision <draft-revision> --file schedule.json`
accept a `ComponentScheduleInput`. With `"notification": true`, an optional
`reminderTime` sets the time of day of each occurrence's reminder in the study's
enrollment time zone, for example
`{"scheduleDefinition":{"type":"repeated","pattern":{"type":"daily","hour":9}},"completionPolicy":"sameDay","notification":true,"reminderTime":{"hour":8,"minute":30}}`.
Without it, the reminder fires at the occurrence's due time. The server refuses a
reminder time without notifications. The CLI checks that the reply carries the
notification setting and reminder time it sent.

## Validation

`trove questionnaire validate --study <study-id> --component <component-id>`
validates the stored resource and prints one `QuestionnaireValidation` document: the
`status`, the SHA-256 digest of the validated bytes, the draft revision it was read
at, the validator identity and contract, and every finding in `diagnostics`. Each
finding has a `severity`, a `source` (`fhir`, `grove` or `trove`), a `rule`, the
FHIRPath `path` of the element, the `language` of a translation it concerns and,
for Trove's rules, a `nextAction`. The command changes nothing and its result is
not publication evidence. It requires a grant that permits validation when used
with `--delegation`.

`trove study validate <study-id> --revision <draft-revision>` validates the exact
draft revision and prints one `StudyDraftValidation` document. `blockers` lists the
findings that prevent publication, each naming its `componentId` where it concerns
a component; `advisories` lists warnings and information. A `candidate` is present
only when the status is `valid`.

Both commands print their result before exiting with a status-specific code:

| Exit code | Status | Meaning |
|---|---|---|
| 0 | `valid` | No finding is an error and no check was reported as skipped. |
| 2 | `invalid` | At least one finding is an error. |
| 3 | `incomplete` | A check could not be evaluated, so validity is not established. |
| 4 | `unavailable` | The validator could not be reached; validate again later. |

Request failures use the [machine error exit codes](#machine-errors) and print no validation report.

## Scenarios

`trove questionnaire scenario --study <study-id> --component <component-id> --file scenarios.json`
evaluates named synthetic answer sets against the stored resource and prints one
`QuestionnaireScenarioReport` document: the branching graph, and for each scenario
the state of every item instance, the outcome of each condition and the answers a
completed response keeps. The file holds `{"scenarios": [...]}`; each scenario has a
unique `name` and its answers in `item`, in the shape of `QuestionnaireResponse.item`.
The command changes nothing, and a grant that permits inspection suffices with
`--delegation`. It exits 0 when the graph and every scenario are fully evaluated and
3 when a condition, expression, dependency cycle, answer or a warning in the graph
leaves the analysis incomplete. Request failures use the [machine error exit codes](#machine-errors)
and print no scenario report. The [study model](../docs/Study-Model-and-Research-Workflows.md#branching-scenarios)
describes the evaluation rules.

## Language Approvals

Publication requires an administrator's approval of each administration language
of each questionnaire, for the exact stored resource.
`trove study approve-language <study-id> --component <component-id> --sha256 <digest> --language <language>`
approves one language. `--sha256` names the digest of the resource you reviewed,
as `trove study validate` reports it for the questionnaire; the server refuses an
approval when the stored resource has a different digest. The command prints the
`QuestionnaireLanguageApproval`, also when the same approval is already in force.
`trove study revoke-language-approval <study-id> --component <component-id> --approval <approval-id>`
revokes one. Both use interactive administrator authority and do not change the
draft revision. Validate the draft again before publishing. Admit a translation
language through `trove questionnaire import` or the questionnaire form before
approving it.

## Document Authoring

Use an existing questionnaire component and a reviewed draft revision.
`authoring create` accepts a text, DOCX or PDF file up to 256 KiB.
Reuse the same request UUID, document and revision for an exact admission retry.
`authoring extract` returns the job with its source passages when extraction
succeeds. When present, `extractorIdentity` identifies the worker build with
a `sha256:` fingerprint. Each command uses the connection and credential options
above. Pass `--delegation <id>` for a grant that permits the operation.

```bash
connection=(--server "$server" --token-file "$credential_file")
job=$(trove authoring create --study "$study" --revision "$revision" --request-id "$request" \
  --format docx --file "$document" "${connection[@]}" | jq -er .id)
trove authoring extract "$job" --study "$study" "${connection[@]}"
trove authoring candidate "$job" --study "$study" --file "$proposal" "${connection[@]}"
trove job get "$job" --study "$study" "${connection[@]}" > review.json
```

After extraction, researchers with current study edit access can use `trove authoring hosted-candidate` to generate and validate a proposal.
The connection must belong to the study’s group and its policy must cover the signed-in researcher.

```bash
trove authoring hosted-candidate "$job" --study "$study" --revision "$revision" \
  --component "$component" --connection "$inference_connection" --request-id "$generation_request" "${connection[@]}"
trove job get "$job" --study "$study" "${connection[@]}" > review.json
```

Hosted generation returns the selected IDs, job status and review digests.
Read the job explicitly to inspect the saved candidate and source passages.

After an uncertain attempt, run `trove job get` first.
It returns the current saved review, which may come from an earlier attempt.
Keep the original request UUID for any retry.
A new UUID identifies a new generation attempt.

The proposal JSON contains `componentId`, `instrument`, `citations`,
`unresolved` and `scenarios`. Cite the exact wording of each question and answer
option in every questionnaire language at its extracted passage location. Each
scenario includes exact synthetic QuestionnaireResponse JSON and the expected
state of each evaluated item instance. Review the passages, the candidate's
questionnaire, its administration languages, unresolved questions, and validation
and scenario results in the same job response before applying.

```bash
trove authoring apply "$job" --study "$study" \
  --revision "$(jq -er .baseRevision review.json)" \
  --digest "$(jq -er .candidate.questionnaireDigest review.json)" \
  --review-sha256 "$(jq -er .reviewSHA256 review.json)" "${connection[@]}"
```

Apply replaces the existing component and advances the draft revision. It
requires the questionnaire digest and the exact server-issued `reviewSHA256`.
A new review is required if the candidate changes, even when the questionnaire
bytes stay the same. If apply is interrupted, read the job to check
`appliedRevision` before retrying. After a different draft edit, create a new
job at the current revision.

`authoring get` and `job get` read the same server state. `authoring cancel`
and `job cancel` cancel the same server job and clear its retained source
content. Each requires the job ID and `--study`. Interrupting a CLI command
stops local waiting. Use the cancel command to request server-side cancellation.

## Command Parity

| Operation | CLI | Result or boundary |
|---|---|---|
| Study draft | `study create/get/edit` | Typed study with draft revision. Edits require the reviewed revision. |
| Draft readiness and publication | `study validate/publish` | Validation report or exact candidate publication. |
| Questionnaire | `questionnaire import/export/validate/scenario` | One multilingual component, original bytes on export, diagnostics and scenario results. |
| Draft schedules | `study schedule list/add/replace` | A component's schedules. Writes require the reviewed revision. |
| Language approval | `study approve-language/revoke-language-approval` | Approval of one administration language for the exact stored resource. |
| Study measurements | `study data` | One page, default 20 records. |
| Participant status | `study participants` | One page of enrollment status, default 10, at most 25, continued with `--after`. |
| Omitted records | `study omissions` | One page, default 50 entries, with counts by stream, kind and reason. |
| Study task assignments | `study tasks` | One page of current questionnaire assignments, default 50. |
| Study audit history | `study audit` | One page, default 50 events. Requires study group administration and audit-reader access. |
| Recording | `study recording` | One file at an explicitly selected destination. |
| Study lifecycle | `study lifecycle/transition` | Current state with its state tag, transitions, and a state change bound to that tag. |
| Frozen study export | `export create/execute/get/page/download` | Captured membership, member index pages and a verified archive. |
| Draft delegation | `delegation create/list/revoke` | Scoped, time-limited draft access for a registered client. |
| Document authoring | `authoring create/extract/candidate/hosted-candidate/apply` | Source extraction, candidate review and revision-bound replacement. |
| Authoring job status and cancellation | `job get/cancel`, `authoring get/cancel` | One study-scoped job as JSON. |
| Inference connection | `inference routes/create/get/rotate/disable/approve/revoke/check` | Group-scoped administration and a connection check. |

`study data`, `study omissions` and `study audit` accept `--limit 1` through
`--limit 100` and a UUID `--before` cursor. For example, pass the non-null
`nextBefore` from `trove study audit "$study" --limit 10` to
`trove study audit "$study" --limit 10 --before "$cursor"` with the same
connection options. Stop when the cursor is null or absent. Every request checks
the current caller's authority.

With a reviewed study revision and an authorized protected credential file,
the repository's English/German example can be imported and exported from Bash:

```bash
connection=(--server "$server" --token-file "$credential_file")
fixture=TroveAPI/Tests/Fixtures/MultilingualQuestionnaires/bilingual-de.json
component=$(trove questionnaire import --study "$study" --revision "$revision" \
  --name Wellbeing --file "$fixture" "${connection[@]}" | jq -er .id)
trove questionnaire validate --study "$study" --component "$component" "${connection[@]}"
trove questionnaire export --study "$study" --component "$component" "${connection[@]}" > exported.json
cmp "$fixture" exported.json
```

A draft translation requires separate language review.

To edit the component, read the study again and review its current revision.
Run the same import with `--component "$component"`, the reviewed revision and
the edited multilingual file. The server replaces that component at the stated
revision.

## Inference Connections

Use an interactive researcher sign-in with the required group permissions.
`trove inference create` creates an inactive connection on a registered route.
Use `trove inference routes --group "$group"` to list the available routes.
When a route includes a default grant, pass its `defaultRevision` and `grantSequence` to create with `--default-revision` and `--grant-sequence`.
For `create` and `rotate`, use `--credential-file` with an owner-only regular file or pipe the exact bytes to `--credential-stdin`.
Supply the credential without a trailing newline.
With `--credential-stdin`, use a stored sign-in or `--token-file`.
For an exact retry, keep the original idempotency UUID and inputs.
Successful writes print a JSON receipt containing only `connectionId` and `credentialVersion`.

```bash
trove inference create --group "$group" --route "$route" --label "$label" \
  --idempotency-key "$request" --credential-file "$provider_key_file" "${connection[@]}"
```

The remaining connection commands take the connection UUID and `--group`.
Use `trove inference get` to read the current route generation, revision and evidence digest.
Review the registered policy before approving it.
The principals file is a JSON array of exact `issuer` and `subject` pairs.

```bash
trove inference approve "$inference_connection" --group "$group" \
  --route-generation "$route_generation" --route-revision "$route_revision" \
  --evidence-sha256 "$evidence_digest" --valid-until "$expiry" \
  --principals-file "$principals_file" "${connection[@]}"
```

`trove inference check` runs a fixed synthetic provider check and returns its outcome.
Approval is a separate operation.

## Machine Errors

A failed command writes one JSON document to standard error, for example
`{"error":{"code":"conflict","httpStatus":412}}`. The HTTP status is present
for server rejections.
When the server explains a refusal with validation findings, such as a publication whose collection route became unavailable, `diagnostics` lists them in the form of the validation reports.
Other server response text and credentials are omitted.
An uncertain hosted generation can include a `recovery` hint with the job, study and request IDs, also for HTTP 403, 409, 412 and server error responses.
When `export create` or `export execute` fails while an archive is prepared, the document includes the `exportId`.
Validation results use the standard-output contract above, including exits 2–4.
Interactive `login` prints its browser URL to the terminal before any final
diagnostic. Commands that accept token input require no interactive prompts.

| Exit | Error code | Meaning |
|---|---|---|
| 1 | `request_failed`, `http_error` | Transport or decoding failure, or another HTTP rejection. Verify state before retrying a write. |
| 1 | `output_failed`, `output_exists`, `recording_too_large` | Output could not be delivered. |
| 1 | `partial_export_output` | An export download stopped after writing part of the archive to standard output. Discard that output. |
| 1 | `export_preparation_blocked` | Archive preparation is blocked. |
| 1 | `export_preparation_pending` | The archive was not ready within the waiting time. |
| 10 | `unauthenticated` | HTTP 401. |
| 10 | `login_required` | Sign in for this server and client or supply a token. |
| 11 | `forbidden` | HTTP 403. |
| 12 | `conflict` | HTTP 409 or 412. Read the current state before deciding whether to retry. |
| 69 | `login_unsupported` | Use token input on this platform. |
| 64 | `invalid_arguments`, `invalid_input`, `invalid_credential`, `invalid_endpoint` | Correct the invocation, input or credential source. Use command help for accepted arguments. |
| 64 | `terminal_output` | Redirect the standard output of an export download to a file or a pipe. |
| 64 | `interactive_terminal_required`, `invalid_issuer` | Run sign-in in an interactive terminal with a valid issuer URL. |
| 1 | `identity_provider_failed`, `callback_unavailable`, `login_timed_out`, `login_denied`, `login_failed`, `credential_store_failed` | Sign-in or credential storage failed. |
| 1 | `revocation_failed` | The local sign-in was removed. The identity provider did not confirm revocation. |

## Exact Publication

Run `trove study validate <study-id> --revision <draft-revision>`. Review the
returned candidate ID, revision, archive digest, questionnaire evidence, validator
identity, execution capability, expiry and any advisories. Then an authorized
administrator can run
`trove study publish <study-id> --validation <candidate-id> --revision <draft-revision>`.

Publication never implicitly validates or selects the latest draft. Retain the
candidate ID and revision: the server uses that pair for an exact authorized
publication retry if a response is lost. Other writes are not retried automatically;
after an ambiguous transport failure, inspect server state before repeating them.

## Study Lifecycle

`trove study lifecycle <study-id>` prints the study's recruitment, execution and archive state with its `stateTag`, and its transitions newest first.
Pass the returned `nextBefore` to `--before` for older transitions.
`trove study transition <study-id> <command> --state-tag <tag> --reason <text> --command-id <uuid>` applies `pause`, `resume`, `closeRecruitment`, `closeDataCollection` or `archive` to the state you read; `--policy-reference` names the approval or protocol section it follows.
The command uses interactive administrator authority and prints the transition with the resulting state.
Choose a new `--command-id` for each command and pass the same one to retry an uncertain result.
Read the state again after a change.
Closing data collection and archiving cannot be undone.

## Frozen Study Exports

Export operations require an interactive researcher with a study-group role and both the `data-reader` and `principal-investigator` capabilities in that group.
Supply the normal connection options to each command.

```sh
trove export create --server "$server" --token-file "$token_file" --study "$study" --request-id "$request"
trove export get --server "$server" --token-file "$token_file" "$export_id" --study "$study"
trove export page --server "$server" --token-file "$token_file" "$export_id" --study "$study" --offset 0 --limit 20
trove export download --server "$server" --token-file "$token_file" "$export_id" --study "$study" > study.tar
```

Creation captures current versions by default.
Use `--history` to include eligible superseded versions.
Reuse the request ID, scope and version policy when retrying an interrupted capture.
By default, creation waits up to 60 minutes for preparation and reports progress on an interactive terminal.
Use `--wait-minutes` to wait between 1 and 1440 minutes.
Preparation continues on the server when the command stops waiting; `trove export execute` with the reported `exportId` continues it.
A token from `--token-file` or `--token-stdin` is not renewed, so use a stored sign-in for a wait longer than the token's lifetime.
Use `--queue-only` to capture the membership, then run `trove export execute <export-id> --study <study-id>` to prepare the archive under a fresh authorization check.

### Capture Scope

The default scope includes tasks and questionnaire responses, clinical documents and all eligible measurement types.
Use `--no-tasks`, `--no-clinical-documents` or `--no-measurements` to omit a category.
Repeat `--measurement 'profile-url|source-token'` to select specific measurement types.
A profile URL without a source token selects all its sources.
Use `--start` and `--end` with RFC 3339 timestamps for an inclusive start and exclusive end.
Repeat `--subject` to restrict the export to listed study-scoped subject UUIDs, or use `--no-subjects` to select none.
A capture includes only task occurrences that had opened by the capture time.

### Archive

The archive contains typed NDJSON partitions, the retained definitions, `codebook.json`, and `manifest.json` with each file's byte count and SHA-256.
Measurement data can be partitioned by selection.
Task entries use the Grove Study Exchange and keep the status at capture, including completed, failed and excused occurrences.
Completed tasks refer to the accepted QuestionnaireResponse, and retained definitions include the exact published Questionnaire bytes.
The archive includes counts and reasons for retained collection omissions that match the capture scope.

`trove export page` reads the member index in pages of at most 100 entries.
`trove export download` verifies the archive size and SHA-256 before writing it to stdout, and refuses to write to a terminal.
Every download rechecks current access to the captured members.
A denied member blocks disclosure of the entire archive.
