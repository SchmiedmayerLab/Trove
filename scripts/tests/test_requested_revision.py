#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

"""Admit only requested commits that a branch of the repository contains."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/check-requested-revision.py"
# Fixture repositories use an isolated Git configuration and an unsigned throwaway history.
ENVIRONMENT = {
    "PATH": os.environ["PATH"], "HOME": "/nonexistent", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.com",
    "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.com",
}


class RequestedRevisionTests(unittest.TestCase):
    def git(self, directory: Path, *arguments: str) -> str:
        return subprocess.run(["git", *arguments], cwd=directory, env=ENVIRONMENT, capture_output=True,
                              text=True, check=True, timeout=30).stdout.strip()

    def commit(self, directory: Path, message: str) -> str:
        self.git(directory, "commit", "--quiet", "--allow-empty", "--message", message)
        return self.git(directory, "rev-parse", "HEAD")

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        origin = root / "origin"
        origin.mkdir()
        self.git(origin, "init", "--quiet", "--initial-branch", "main")
        self.branch = self.commit(origin, "on main")
        self.commit(origin, "main head")
        self.git(origin, "switch", "--quiet", "--create", "pull")
        self.pull = self.commit(origin, "only in a pull request")
        self.git(origin, "update-ref", "refs/pull/1/head", self.pull)
        self.git(origin, "switch", "--quiet", "main")
        self.git(origin, "branch", "--quiet", "--delete", "--force", "pull")
        # The workflow checkout is a shallow clone of the workflow's own commit.
        self.clone = root / "clone"
        self.git(root, "clone", "--quiet", "--depth", "1", f"file://{origin}", str(self.clone))

    def check(self, revision: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, "-B", str(SCRIPT)], cwd=self.clone,
                              env={**ENVIRONMENT, "REQUESTED_REVISION": revision},
                              capture_output=True, text=True, timeout=60, check=False)

    def test_branch_commits_are_admitted_and_others_refused(self) -> None:
        self.assertEqual(self.check(self.branch).returncode, 0)
        for revision in (self.pull, "0" * 40, self.branch[:12], self.branch.upper(), "", "--all"):
            with self.subTest(revision=revision):
                result = self.check(revision)
                self.assertEqual(result.returncode, 1)
                self.assertIn("not on a branch", result.stderr)
        # The requested SHA itself is never fetched.
        with self.assertRaises(subprocess.CalledProcessError):
            self.git(self.clone, "cat-file", "-e", self.pull + "^{commit}")


if __name__ == "__main__":
    unittest.main()
