#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Require a requested commit to be on a branch of this repository.

Checkout fetches any commit of the fork network by its SHA. This check fetches only the
repository's branches, never the requested SHA, so the commit is known only if a branch contains it.
"""

import os
import re
import subprocess
import sys


def git(*arguments: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", *arguments], capture_output=True, text=True, timeout=300, check=False)


def reachable(revision: str) -> bool:
    if re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        return False
    shallow = git("rev-parse", "--is-shallow-repository").stdout.strip() == "true"
    fetch = git("fetch", "--no-tags", *(["--unshallow"] if shallow else []), "origin",
                "+refs/heads/*:refs/remotes/origin/*")
    if fetch.returncode != 0:
        raise RuntimeError("Could not fetch the repository's branches")
    branches = git("branch", "--remotes", "--contains", revision)
    return branches.returncode == 0 and branches.stdout.strip() != ""


def main() -> int:
    try:
        if reachable(os.environ.get("REQUESTED_REVISION", "")):
            return 0
        print("The requested commit is not on a branch of this repository.", file=sys.stderr)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Requested commit check failed: {error}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
