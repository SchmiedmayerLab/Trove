<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# Engineering and Verification

Implementation scope and acceptance criteria belong in
[GitHub issues](https://github.com/SchmiedmayerLab/Trove/issues). This page records
the engineering requirements shared by those features. Local commands and test
setup are maintained in the [shared check guide](https://github.com/SchmiedmayerLab/Trove/blob/main/scripts/README.md)
and the component READMEs.

## Code and Contract Ownership

Use a modular Swift server with explicit domain operations and adapters for
storage, identity and external providers. Prefer existing Grove components;
extract a shared package when there is a second concrete use, not just similar
type names.

OpenAPI owns the HTTP contract. Regenerate Swift and TypeScript consumers when it
changes. Shared fixtures test that clients interpret the contract consistently.
Typed states, bound SQL parameters and explicit transaction handles keep
authorization and persistence rules visible in the code.

## Schema Changes

Development uses fresh, disposable databases. Update the canonical schema and
coordinated clients rather than adding legacy import or upgrade machinery for
test data. Recreating a database must be an explicit operation on an identified
disposable setup.

A deployment that retains real study data needs a reviewed upgrade and recovery
procedure before its first subsequent schema change. This applies to a research
pilot as well as a production service. Preserve consent, grants, receipts,
artifacts and pending work; an application rollback does not undo a database change.

## Feature Verification

Test the accepted state and forbidden side effects, not only HTTP status codes.
For a changed operation, cover the relevant cases:

- Successful execution, denied access and unavailable required validation or audit.
- Exact retries, altered retries, stale versions and concurrent writes.
- Interruption before and after commit, restart and permission removal.
- Cross-study isolation and retention of queued or previously accepted work.

Use deterministic fixtures and isolated service namespaces. Database and
object-store behavior needs tests against those services, not only in-memory
substitutes. Shared contract fixtures should identify their exact versions.

Run focused regressions while implementing, then the affected component's shared
CI command. Record source and dependency revisions, commands, executed and skipped
counts, and evidence locations. A skipped suite or an empty test selection is not
a passing result. A quarantined test needs an owner, repair issue and expiry.

UI checks include localization, accessibility and appropriate client versions.
Simulator tests cover the current local client workflow; they do not verify
physical-device background collection or data protection.

## Continuous Integration

[Build and Test](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/build-and-test.yml) runs the jobs of the
components a change touches. Manual runs and the weekly scheduled run select every
component. `Required Verification` passes only when every selected job succeeded.
The secret scan and the dependency vulnerability scan run on every change, and the
[verification commands](https://github.com/SchmiedmayerLab/Trove/blob/main/AGENTS.md#verification) run the same checks locally.
[Static Analysis](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/static-analysis.yml) runs SwiftLint and Swift
CodeQL, and [CodeQL](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/codeql.yml) analyzes JavaScript,
TypeScript, Python and the GitHub Actions workflows. The workflows and
[`.github/rulesets/main.json`](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/rulesets/main.json) define the exact jobs,
triggers and required checks.

## Image Candidates

The [Dev Stack](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/dev-stack.yml) workflow builds the server and
dashboard images once on AMD64 and ARM64 runners, scans and tests them, and keeps
the tested archives with their provenance and SBOMs. When candidate publication is
enabled, [Publish Verified Images](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/publish-images.yml) publishes these
exact archives to `ghcr.io/schmiedmayerlab/trove-server` and
`ghcr.io/schmiedmayerlab/trove-web` after required verification on `main`;
`Trove-Published-Candidate/candidate.json` records their digests. Publishing a
candidate does not deploy it.

## iOS Distribution

The iOS Distribution workflow (`.github/workflows/ios-distribution.yml`) runs the lanes
of `TroveiOS/fastlane/Fastfile`. A push to `main` that changes the app, its API contract
or the workflow archives the Release build without Apple credentials or explicitly
forwarded repository secrets and checks its identifier, version, hostname setting,
privacy manifest and icon. This dry run does not cover
signing, export and upload.

Every job that signs or uploads is skipped unless the variable `TESTFLIGHT_ENABLED` is
exactly `true`. GitHub resolves it like any Actions variable, so an organization variable
of that name applies when the repository has none. The run summary names a skipped release.
With the variable set, a push also continues to the TestFlight upload. The plan job reads
the variable. A repeated run can read it again or reuse the result of its first attempt, so
the signing and upload jobs also require the first attempt of a run; a repeated job or run
skips them. To switch distribution off, set the repository variable to `false`, cancel every
unfinished run of the workflow, including approved jobs that are queued or running, and
check App Store Connect for an upload that had already started. The variable does not affect
lanes started outside this workflow. A manual start on `main` runs one operation:

| Operation | Result |
| --- | --- |
| `dry-run` | Archives and checks the app without signing. It needs no activation and runs on any branch. |
| `rehearsal` | Archives, signs, exports and inspects the app without uploading it. |
| `testflight` | Also uploads the build, waits for Apple's processing and assigns it to the internal group. |
| `upload-metadata` | Uploads the text in `TroveiOS/fastlane/metadata` to the App Store listing. |
| `upload-screenshots` | Replaces all screenshots of the listing with the images committed in `TroveiOS/fastlane/screenshots`. |

Before a job can read signing or upload credentials, the release gate waits for the
required checks and requires their success on that exact commit, and a reviewer of the
`testflight` or `app-store-listing` environment approves the job. The gate takes the names
of the required checks from the rules of `main` and accepts results from GitHub Actions
only. It reads the rules and the protection of the environment again for each decision and
requires at least one identified reviewer at its last check. GitHub applies the protection
that the environment has when the job starts, so cancel waiting releases before changing
the protection of an environment. If a newer push cancelled the checks of a commit, that
commit is uploaded only after its checks were repeated successfully.

The run summary shows the reviewer the commit and version, with the build number and
hostname of a build or the text of a listing upload. After a build it records the Xcode
and fastlane versions, the names of the entitlements and the SHA-256 digest of the
exported file. After a successful upload it also records Apple's processing result.

The reviewer is the control. The gate saves the reviewer from looking up the checks, but
someone with write access can create a check run with the name of a required one. Check
the commit before approving it. Uploads do not wait for each other, and GitHub keeps an
unanswered request for up to 30 days. Approve the newest request and reject older ones.

Run a rehearsal before the first upload and after a change to signing, entitlements or
the Xcode version. The app version is `MARKETING_VERSION` in the project. The build
number is the run number of the workflow, so TestFlight build numbers increase with
gaps. A repeated run skips signing and upload, so recovery always starts a new run. Renaming or recreating the workflow file
restarts the count, and Apple refuses numbers that are lower than an uploaded one. No
operation submits anything for review.

### Activation

TestFlight needs these Apple records of the project's developer team:

- the App ID `edu.stanford.trove` with HealthKit, including clinical records and background
  delivery;
- an Apple Distribution certificate and an App Store profile for this App ID;
- an app record with an internal testing group in App Store Connect;
- an App Store Connect API key.

GitHub needs two environments. Each has a required reviewer, accepts only the branch
`main` and does not let administrators bypass its protection. The gate refuses other
settings.

| Environment | Secrets |
| --- | --- |
| `testflight` | `BUILD_CERTIFICATE_BASE64`, `P12_PASSWORD`, `BUILD_PROVISION_PROFILE_BASE64`, `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_BASE64` |
| `app-store-listing` | `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_BASE64` |

Repository variables name the deployment host (`TROVE_APP_HOSTNAME`) and the internal
group (`TESTFLIGHT_GROUP`). Create the repository variable `TESTFLIGHT_ENABLED` with the
value `false` first, and check that no organization variable of that name exists. It is
set to `true` last.

Before setting `TESTFLIGHT_ENABLED`, verify in the runner settings of the organization
and the repository that the label `xcode-27` selects hosted runners only. The jobs stop on
a self-hosted runner, but only after the shared workflow has installed the certificate and
received the secrets there. Also review the pinned shared workflows before activation.

A rehearsal runs in the `testflight` environment, so its job can also read the upload
secrets. Its lane does not upload. Approve a rehearsal with the same care as an upload.

### Failed Uploads

- If the job fails before the upload, fix the cause and start a new run.
- If Apple rejects the upload or its processing fails, start a new run instead of
  repeating the failed job. The new run has a new build number; Apple does not accept
  a number twice.
- If the wait for processing times out, look up the build number in App Store Connect
  first. Assign a processed build to the group there, or start a new run.
- After processing, the lane reads the group again and fails unless it is still internal
  and receives every build or has this build assigned.
- Expire a faulty build in App Store Connect before distributing its replacement.

### External Testing and App Store Review

Both need a separate approval and an export without `testFlightInternalTestingOnly`,
which the archive lane sets so that Apple refuses the build for external testers and the
App Store. Distributed builds have SensorKit disabled but still contain its usage texts,
an empty privacy policy URL, its background task identifier and the background mode
`processing`. Remove or justify them first.

- External testing also needs a beta description, a feedback address, review contact
  details, a demo account and Apple's beta review.
- An App Store release also needs a confirmed app name, a privacy policy URL, the privacy
  answers, an age rating, review contact details, a demo account, a build selected for
  the version, and its submission to App Review in App Store Connect. The listing text
  and the screenshots come from the upload operations. The privacy answers must match
  `TroveiOS/Trove/PrivacyInfo.xcprivacy`, which includes the contents of clinical documents,
  free-text metadata of HealthKit samples, such as notes, which study exports keep unfiltered,
  the region of residence as coarse location, and the audit of access to consent records, receipts and collection plans. The publisher confirms them before distribution.

## Local Development and Deployment

Use disposable Docker services for integration and a local Kubernetes setup for
orchestration checks. Exercise the real identity provider, database, object store
and validator. Test interrupted writes, repeated delivery, withdrawal and recovery
against these services.

The application connects through PostgreSQL, S3-compatible storage and OIDC.
Cloud SDKs and Kubernetes APIs stay in deployment adapters. A Kubernetes base can
share application manifests while target configuration supplies workload identity,
secrets, ingress, storage and backups. Each target still needs verification:
S3 compatibility does not imply native GCS support, and managed PostgreSQL must
provide the required extensions and privileges.

Before a field deployment, verify the selected target's access controls,
encryption, network policy, volume durability, certificate renewal and recovery
with synthetic data. Restoration must reconcile identity, erasures and revoked
permissions before serving records or resuming external work.

A participant-facing deployment requires research and operational owners,
approved content, a supported device matrix and defined acceptance measures.
