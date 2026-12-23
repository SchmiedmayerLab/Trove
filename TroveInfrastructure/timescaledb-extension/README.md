<!--

This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT

-->

# TimescaleDB extension candidate

This filesystem image supplies TimescaleDB 2.32.3 to the PostgreSQL 18.7 Trixie operand through a CloudNativePG ImageVolume.
It contains the Apache extension, loader, control and install SQL, licenses, and package inventory.
PostgreSQL runs in the operand.

`stage.sh` checks the two Timescale Packagecloud DEBs for the selected architecture before extraction.
The source packages are version `2.32.3~debian13-1807` from the [TimescaleDB 2.32.3 release](https://github.com/timescale/timescaledb/releases/tag/2.32.3).
The Debian-format inventory describes the two packages represented by the staged files.
It provides package identity to the scanner.
Review Timescale's advisories for the vendor packages when evaluating the scan.

The [extension workflow](../../.github/workflows/timescaledb-extension.yml) builds on native Linux AMD64 and ARM64 and packages the image with the same artifact tool as Server and Web.
`verify-kind.sh` takes the architecture, checksum-pinned CNPG chart, candidate directory, and expected source revision, run and attempt.
It checks the artifact, scan freshness, chart checksum, and OCI contents before contacting Docker or kind.
It requires a native Linux Docker host and creates a disposable kind cluster using a private kubeconfig.
It loads the runtime manifest from the candidate archive and checks its read-only mount, SQL version, disabled scheduler, hypertable and logical restore.
The workflow records the runtime, config and archive digests with the verified workflow identity beside the scan evidence.
A manual run on `main` can retain the validated archives and their evidence as workflow artifacts.

## Publication

The extension workflow publishes the image to `ghcr.io/schmiedmayerlab/trove-timescaledb-oss` from a release tag.
An administrator creates a signed annotated tag named `timescaledb-extension-<TimescaleDB version>-<PostgreSQL major>.<n>` on the verified commit and pushes it:

```sh
git tag --sign --annotate timescaledb-extension-2.32.3-18.1 --message "TimescaleDB 2.32.3 for PostgreSQL 18" <commit>
git push origin timescaledb-extension-2.32.3-18.1
```

The repository's release tag ruleset limits creating, moving and deleting such tags to administrators.
The `<n>` counter allows another publication of the same versions, for example after a new scan.
A manual run with `publish` enabled follows the same path when it is started on such a tag; on a branch it does not publish.

The tag run builds, scans and verifies both architectures, then starts the publication job, which waits for approval by the required reviewers of the `image-publication` environment.
The environment's deployment policy admits the `timescaledb-extension-*.*.*` tag pattern.
Approve before the advisory database of the scans expires and within the seven-day retention of the verified archives; otherwise the job refuses to publish and a new tag or run is needed.
The job runs on a GitHub-hosted runner and checks that the tag is a verified annotated tag on the run's commit and names the versions in the image labels and package inventory.
It checks the environment's reviewers and deployment policy, verifies both retained archives and their runtime proof, and loads and pushes those archives without rebuilding.

Each run pushes one immutable tag per architecture and a multi-architecture index.
The image tag names the TimescaleDB version and PostgreSQL major from the image labels, then the source commit, run and attempt, for example `2.32.3-18-sha-<commit>-<run>-<attempt>` with `-amd64` and `-arm64` for the platform images.
The `Trove-TimescaleDB-Extension-Published-<attempt>` artifact records the repository, tag, index and platform digests, versions and source revision in `publication.json`, and the job summary shows the index digest.

The first publication creates the package as private.
An organization owner sets its visibility to public once in the package settings so that clusters can pull it without credentials.

Reference the index digest in the CloudNativePG `ImageVolume` extension, as in `cnpg-imagevolume.yaml`, so that each node selects its platform image:

```yaml
image:
  reference: ghcr.io/schmiedmayerlab/trove-timescaledb-oss@sha256:<index digest>
```
