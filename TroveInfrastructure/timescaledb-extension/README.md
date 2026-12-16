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

The [candidate workflow](../../.github/workflows/timescaledb-extension.yml) builds on native Linux AMD64 and ARM64 and packages the image with the same artifact tool as Server and Web.
`verify-kind.sh` takes the architecture, checksum-pinned CNPG chart, candidate directory, and expected source revision, run and attempt.
It checks the artifact, scan freshness, chart checksum, and OCI contents before contacting Docker or kind.
It requires a native Linux Docker host and creates a disposable kind cluster using a private kubeconfig.
It loads the runtime manifest from the candidate archive and checks its read-only mount, SQL version, disabled scheduler, hypertable and logical restore.
The workflow records the runtime, config and archive digests with the verified workflow identity beside the scan evidence.
A manual run on `main` can retain the validated archives and their evidence as workflow artifacts.

## Publication

A manual run of the candidate workflow with `publish` enabled publishes the image to `ghcr.io/schmiedmayerlab/trove-timescaledb-oss`.
The publication job starts after both architectures pass verification in the same run and waits for approval in the `image-publication` environment, which also limits the branches it may publish from.
It runs on a GitHub-hosted runner, checks the environment's reviewers and branch policy, verifies both retained archives and their runtime proof, and loads and pushes those archives without rebuilding.

```sh
gh workflow run timescaledb-extension.yml --ref main -f retain_candidate=false -f publish=true
```

Each run pushes one immutable tag per architecture and a multi-architecture index.
The tag names the TimescaleDB version and PostgreSQL major from the image labels, then the source commit, run and attempt, for example `2.32.3-18-sha-<commit>-<run>-<attempt>` with `-amd64` and `-arm64` for the platform images.
The `Trove-TimescaleDB-Extension-Published` artifact records the repository, tag, index and platform digests, versions and source revision in `publication.json`, and the job summary shows the index digest.

The first publication creates the package as private.
An organization owner sets its visibility to public once in the package settings so that clusters can pull it without credentials.

Reference the index digest in the CloudNativePG `ImageVolume` extension, as in `cnpg-imagevolume.yaml`, so that each node selects its platform image:

```yaml
image:
  reference: ghcr.io/schmiedmayerlab/trove-timescaledb-oss@sha256:<index digest>
```
