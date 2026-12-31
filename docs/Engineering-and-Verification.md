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
component, except that a manual run for a requested commit runs only on GitHub-hosted
runners, as described under [image candidates](#image-candidates). `Required Verification` passes only when every selected job succeeded.
The secret scan and the dependency vulnerability scan run on every change, and the
[verification commands](https://github.com/SchmiedmayerLab/Trove/blob/main/AGENTS.md#verification) run the same checks locally.
[Static Analysis](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/static-analysis.yml) runs SwiftLint and Swift
CodeQL, and [CodeQL](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/codeql.yml) analyzes JavaScript,
TypeScript, Python and the GitHub Actions workflows.
Wolfi Runtime Refresh (`.github/workflows/wolfi-runtime-refresh.yml`) runs weekly.
It moves the server, web, validator and authoring worker runtimes to the current Wolfi base and updates the validator packages to their newest builds on both architectures.
It keeps one maintenance pull request open and dispatches verification on its protected, commit-addressed branch.
Later runs reuse that pull request and start only checks that have yet to be dispatched.
The [default branch ruleset](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/rulesets/main.json) defines the required checks.

The macOS jobs of Build and Test run on self-hosted runners that pull request jobs of this repository share and that keep their disks.
Pull requests from forks use GitHub-hosted runners instead.
Every job with an environment, a repository secret or a token that can write runs on a GitHub-hosted runner, which is discarded after the job, and `scripts/tests/test_runner_isolation.py` checks this for every workflow.

## Image Candidates

The [Dev Stack](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/dev-stack.yml) workflow builds the server,
dashboard, FHIR validator and document extractor images once on AMD64 and ARM64
runners, scans and tests them, and keeps the tested archives with their provenance
and SBOMs. Each image carries its source commit in the
`org.opencontainers.image.revision` label. When candidate publication is enabled,
[Publish Verified Images](https://github.com/SchmiedmayerLab/Trove/blob/main/.github/workflows/publish-images.yml) publishes these
exact archives to `ghcr.io/schmiedmayerlab/trove-server`, `trove-web`,
`trove-fhir-validator` and `trove-authoring-worker` after required verification on
`main`. The tag `sha-<commit>-<run>-<attempt>` names the multi-architecture image,
and the same tag with `-amd64` or `-arm64` names each platform image.
`Trove-Published-Candidate/candidate.json` records the clean source commit and its file digest, run, tag,
validator identity and the index and platform digests of every image.
The TimescaleDB Extension workflow (`.github/workflows/timescaledb-extension.yml`)
builds and verifies the PostgreSQL extension image from the recipe in
`TroveInfrastructure/timescaledb-extension`
and publishes it to `ghcr.io/schmiedmayerlab/trove-timescaledb-oss` from a signed release tag.

A manual run of Build and Test with a full commit SHA as `revision` verifies that
commit on GitHub-hosted runners, for example one on a feature branch of this
repository, and with `publish` set publishes it as a development candidate under the
same tags. The publication job runs the scripts of the workflow's own revision,
verifies the tested archives, scans the loaded images again and pushes them; it never
checks out the requested commit. The requested commit's code runs in the jobs that
build, scan and package its images, so the publication job does not rely on their
scan result. These jobs also
share the default branch's cache scope before approval; the publication job uses no
cache.

Every publication waits for approval in the `image-publication` environment, whose
deployment branch policy and required reviewers decide which branches may publish.
The approver reviews the commit before approving. A development deployment of a
candidate applies the images and source commit recorded in its evidence, so this
approval also covers what that deployment applies. Approval must arrive before the
vulnerability database's next update recorded in the scan results, or verification
fails and the run must be repeated. Re-running only the failed jobs of a run also
fails verification, because the archives are bound to the run attempt that built
them. A development candidate of a commit outside `main` cannot become a release.

The environment must exist with required reviewers and a deployment branch policy
that admits protected branches or names specific branch patterns, not only `*`,
before this workflow reaches `main` while `TROVE_CANDIDATE_PUBLICATION_ENABLED` is
set; otherwise a push creates the environment without protection and the
publication job stops at its approval check. The first publication creates the
`trove-fhir-validator` and `trove-authoring-worker` packages, and an owner sets
their visibility to public once.

While the repository variable `TROVE_DEPLOYMENT_ENABLED` is `true`, after publication on
`main` and on a manual run with `deploy` set,
Deploy (`.github/workflows/deploy.yml`) deploys the published
candidate to the AWS development environment in the `dev` GitHub environment, whose
deployment branch policy decides which branches may deploy. It invokes the deployment
function with the recorded commit and digests, waits until the instance serves the
commit and runs a smoke check. It stops for an earlier commit, a schema change or an
instance that does not report its revision. `TroveInfrastructure/AWS.md` describes it
under Automatic Deployment.

## Releases

A release promotes a published candidate and builds nothing.
A signed annotated tag such as `1.2.0` or `1.2.0-beta.1` on a `main` commit starts the Release workflow (`.github/workflows/release.yml`).
Prereleases and versions below 1.0.0 deploy to `staging`, all other versions to `production`.

The workflow takes the newest Build and Test run on `main` that published a candidate of the tagged commit, and passes over runs that published another commit.
Required Verification, both architecture checks and the publication must have passed in it; the evidence lists the components that the run skipped.
A commit whose push published no candidate needs a manual run on `main` with `publish` set while it is the head.
The same applies to a run that was re-run, because GitHub does not record which attempt an approval belongs to.
It checks that:

- the tag is annotated, names the version, is on the commit and has a signature that GitHub verified,
- the candidate was built from the unchanged commit, and its publication was approved,
- every image has a vulnerability inventory without findings on AMD64 and ARM64,
- the registry holds exactly the scanned images under the published digests, each with an SBOM and provenance that name it,
- the dependency inventory covers the lockfiles of the commit and has no findings,
- the target environment requires reviewers and admits the tag.

The GitHub release holds `release-evidence.json` with these results, the dependency graph, the build inputs, the contract and schema versions, the completed checks and the boundaries of the recovery evidence, and `release-inventories.tar.gz` with the SBOMs and inventories.
The Deploy workflow then deploys the unchanged candidate record after the approval in the target environment.
When the instance already serves the commit, the workflow changes nothing.
Every release ends with a confirmation that the environment completed the sync of its digests and is healthy, and otherwise fails.
The workflow reads the tag again right before it creates the release and right before it deploys, and stops if the tag changed.
A stable release also deploys the documentation of the verified commit.
`TroveInfrastructure/AWS.md` describes the settings of `staging` and `production` under Automatic Deployment.
The evidence of a candidate is kept for 90 days, so a release needs a candidate that is not older.

A manual run of the workflow is a dry run.
It takes an unused version, a target environment and a commit on `main`, runs the same verification and keeps the evidence as the artifact `Trove-Release-Evidence`.
It creates no tag, release, image or deployment. A dry run can also name `dev` as its target.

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
with synthetic data. A restore goes to the latest recoverable point and loses the
changes made after it, including erasures and revocations, so the lost window is
recorded. Every session and token is ended and recorded sign-in disables are
applied again. The service and external work stay stopped until the restored data
is reconciled.

A participant-facing deployment requires research and operational owners,
approved content, a supported device matrix and defined acceptance measures.
