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
