# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Wolfi runtime refresh: version selection and pin rewriting."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("refresh", ROOT / "scripts/refresh-wolfi-runtime.py")
assert SPEC is not None and SPEC.loader is not None
REFRESH = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REFRESH)
DIGEST = "sha256:" + "a" * 64


class WolfiRuntimeRefreshTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        for path in (REFRESH.SERVER, REFRESH.RUNTIME, REFRESH.MANIFEST):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / path, self.root / path)
        self.names = list(REFRESH.pins((ROOT / REFRESH.RUNTIME).read_text()))

    def test_policy_output_lists_versions_oldest_first(self):
        output = "python-3.15 policy:\n  3.15.2_git20261113-r0:\n    https://apk.cgr.dev/chainguard\n" \
                 "  3.15.2_git20261120-r0:\n    https://apk.cgr.dev/chainguard\n"
        self.assertEqual(REFRESH.parse_policy(output),
                         {"python-3.15": ["3.15.2_git20261113-r0", "3.15.2_git20261120-r0"]})

    def test_newest_version_must_exist_on_every_architecture(self):
        amd64 = {"tool": ["1-r0", "1-r1", "2-r0"]}
        arm64 = {"tool": ["1-r0", "1-r1"]}
        self.assertEqual(REFRESH.newest_common("tool", "1-r0", [amd64, arm64]), "1-r1")
        with self.assertRaises(ValueError):
            REFRESH.newest_common("tool", "1-r0", [amd64, {"tool": []}])

    def test_a_current_pin_that_is_missing_or_newer_fails(self):
        versions = [{"tool": ["1-r0", "1-r1"]}]
        with self.assertRaises(ValueError):
            REFRESH.newest_common("tool", "0-r9", versions)
        with self.assertRaises(ValueError):
            REFRESH.newest_common("tool", "1-r1", [{"tool": ["1-r0", "1-r1"]}, {"tool": ["1-r0"]}])

    def test_refresh_keeps_the_dockerfiles_and_manifest_identical(self):
        current = REFRESH.pins((ROOT / REFRESH.RUNTIME).read_text())
        versions = {name: [current[name], f"9-{name}-r1"] for name in self.names}
        changes = REFRESH.refresh(self.root, DIGEST, [versions, versions])
        self.assertEqual({subject for subject, _, _ in changes}, {f"wolfi-base in {REFRESH.SERVER}", f"wolfi-base in {REFRESH.RUNTIME}", *self.names})
        runtime = (self.root / REFRESH.RUNTIME).read_text()
        manifest = json.loads((self.root / REFRESH.MANIFEST).read_text())["runtimeImages"]
        self.assertEqual(manifest["base"], f"{REFRESH.BASE}@{DIGEST}")
        self.assertIn(f"FROM {manifest['base']}", runtime)
        self.assertIn(f"FROM {manifest['base']}", (self.root / REFRESH.SERVER).read_text())
        self.assertEqual(manifest["packages"], [f"{name}=9-{name}-r1" for name in self.names])
        self.assertEqual(REFRESH.pins(runtime), {name: f"9-{name}-r1" for name in self.names})

    def test_refresh_without_newer_versions_changes_nothing(self):
        runtime = (self.root / REFRESH.RUNTIME).read_text()
        current = REFRESH.BASE_PATTERN.search(runtime).group(0)
        server = self.root / REFRESH.SERVER
        server.write_text(REFRESH.BASE_PATTERN.sub(current, server.read_text()))
        current = current.split("@")[1]
        before = {path: (self.root / path).read_text() for path in (REFRESH.SERVER, REFRESH.RUNTIME, REFRESH.MANIFEST)}
        versions = {name: [version] for name, version in REFRESH.pins(before[REFRESH.RUNTIME]).items()}
        self.assertEqual(REFRESH.refresh(self.root, current, [versions]), [])
        self.assertEqual(before, {path: (self.root / path).read_text() for path in before})

    def test_refresh_rejects_a_malformed_digest(self):
        with self.assertRaises(ValueError):
            REFRESH.refresh(self.root, "latest", [{}])


class WolfiDispatchTests(unittest.TestCase):
    def test_retry_dispatches_only_missing_checks_for_the_unchanged_pull_request(self):
        workflow = (ROOT / ".github/workflows/wolfi-runtime-refresh.yml").read_text()
        step = workflow.split("      - name: Commit, open or update the pull request, and dispatch its checks\n", 1)[1]
        command = textwrap.dedent(step.split("        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            files = Path(directory)
            (files / "changes.md").write_text("Synthetic runtime update\n")
            stub = files / "gh"
            stub.write_text(textwrap.dedent("""\
                #!/bin/bash
                set -euo pipefail
                case "$1 $2" in
                    'api repos/example/repo/git/commits/'*) printf '%040d\n' 1 ;;
                    'api repos/example/repo/git/blobs') printf '%040d\n' 2 ;;
                    'api repos/example/repo/git/trees') cat >/dev/null; printf '%040d\n' 3 ;;
                    'api repos/example/repo/commits/automation/wolfi-runtime')
                        printf '%040d %040d %s\n' 4 3 "$BASE_SHA"
                        ;;
                    'api repos/example/repo/git/ref/heads/automation/wolfi-runtime')
                        printf '%040d\n' "${REF_SHA:-4}"
                        ;;
                    'api --method')
                        if [[ "$3" == GET && "$4" == repos/example/repo/pulls ]]; then
                            printf '[{"number":123,"head":{"ref":"automation/wolfi-runtime","repo":{"full_name":"example/repo"}},"base":{"ref":"%s","repo":{"full_name":"example/repo"}}}]\n' "${PR_BASE:-main}"
                        elif [[ "$3" == POST && "$4" == repos/example/repo/actions/workflows/*/dispatches ]]; then
                            workflow="${4%/dispatches}"
                            workflow="${workflow##*/}"
                            if [[ "$workflow" == repository-standards.yml && ! -e "$RUNNER_TEMP/failed-once" ]]; then
                                touch "$RUNNER_TEMP/failed-once"
                                exit 42
                            fi
                            echo "$workflow" >> "$RUNNER_TEMP/started"
                            echo 123
                        else
                            exit 51
                        fi
                        ;;
                    'api repos/example/repo/actions/runs/123')
                        printf '%040d automation/wolfi-runtime workflow_dispatch\n' "${RUN_SHA:-4}"
                        ;;
                    'run list')
                        [[ " $* " == *" --commit $(printf '%040d' 4) --event workflow_dispatch "* ]]
                        [[ " $* " == *" --branch automation/wolfi-runtime "* ]]
                        if grep -qx "$6" "$RUNNER_TEMP/started"; then echo 123; fi
                        ;;
                    *) echo "Unexpected gh invocation: $1 $2" >&2; exit 50 ;;
                esac
                """))
            stub.chmod(0o700)
            encoder = files / "base64"
            encoder.write_text("#!/bin/bash\necho placeholder\n")
            encoder.chmod(0o700)
            started = files / "started"
            started.touch()
            env = dict(os.environ, PATH=f"{files}:{os.environ['PATH']}", BRANCH="automation/wolfi-runtime",
                       RUNNER_TEMP=str(files), GITHUB_STEP_SUMMARY=str(files / "summary"), REPOSITORY="example/repo",
                       BASE_SHA="0" * 39 + "1", DEFAULT_BRANCH="main")

            def run_step(**overrides):
                return subprocess.run(["bash", "-c", command], cwd=ROOT, env=env | overrides,
                                      capture_output=True, text=True)

            first = run_step()
            self.assertEqual(first.returncode, 42, first.stderr)
            self.assertEqual(started.read_text().splitlines(), ["build-and-test.yml"])
            retry = run_step()
            self.assertEqual(retry.returncode, 0, retry.stderr)
            self.assertEqual(started.read_text().splitlines(), [
                "build-and-test.yml", "repository-standards.yml", "codeql.yml", "static-analysis.yml",
            ])
            self.assertEqual(run_step(REF_SHA="5").returncode, 1)
            wrong_base = run_step(PR_BASE="release")
            self.assertNotEqual(wrong_base.returncode, 0)
            self.assertIn("Unexpected maintenance pull request", wrong_base.stderr)
            started.write_text("")
            self.assertEqual(run_step(RUN_SHA="5").returncode, 1)
            self.assertEqual(started.read_text().splitlines(), ["build-and-test.yml"])


if __name__ == "__main__":
    unittest.main()
