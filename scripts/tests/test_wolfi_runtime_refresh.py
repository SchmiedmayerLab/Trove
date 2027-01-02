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
        for path in (*REFRESH.IMAGES, REFRESH.MANIFEST):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / path, self.root / path)
        self.names = list(REFRESH.pins((ROOT / REFRESH.RUNTIME).read_text()))

    def test_policy_output_lists_versions_oldest_first(self):
        output = "python-3.15 policy:\n  3.15.2_git20261113-r0:\n    https://apk.cgr.dev/chainguard\n" \
                 "  3.15.2_git20261120-r0:\n    https://apk.cgr.dev/chainguard\n"
        self.assertEqual(REFRESH.parse_policy(output),
                         {"python-3.15": ["3.15.2_git20261113-r0", "3.15.2_git20261120-r0"]})

    def test_versions_outside_the_apk_version_characters_are_refused(self):
        for version in ("1.0;touch${IFS}x", "1.0 -r0", "$(id)", "-r0", "1.0`x`"):
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, "Not an apk package version"):
                REFRESH.parse_policy(f"tool policy:\n  {version}:\n    https://apk.cgr.dev/chainguard\n")
        current = REFRESH.pins((ROOT / REFRESH.RUNTIME).read_text())
        crafted = {name: [current[name], "9;touch${IFS}x"] for name in self.names}
        with self.assertRaisesRegex(ValueError, "Not an apk package version"):
            REFRESH.refresh(self.root, DIGEST, [crafted, crafted])

    def test_newest_version_must_exist_on_every_architecture(self):
        amd64 = {"tool": ["1-r0", "1-r1", "2-r0"]}
        arm64 = {"tool": ["1-r0", "1-r1"]}
        self.assertEqual(REFRESH.newest_common("tool", [amd64, arm64]), "1-r1")
        with self.assertRaises(ValueError):
            REFRESH.newest_common("tool", [amd64, {"tool": []}])

    def test_apk_comparison_accepts_newer_candidates_when_the_pin_is_retired(self):
        apk = self.root / "apk"
        apk.write_text(textwrap.dedent("""\
            #!/bin/sh
            case "$1" in
                update) ;;
                policy) printf 'tool policy:\n  1-r8:\n  2-r1:\n  2-r2:\n' ;;
                version)
                    [ "$2" = -t ] && [ "$4" = 2-r0 ] || exit 1
                    case "$3" in
                        1-r8) printf '<\n' ;;
                        2-r1|2-r2) printf '>\n' ;;
                        *) exit 1 ;;
                    esac ;;
                *) exit 1 ;;
            esac
            """))
        apk.chmod(0o700)
        result = subprocess.run(
            ["sh", "-euc", REFRESH.ELIGIBLE_PACKAGE_VERSIONS, "wolfi-versions", "tool=2-r0"],
            env=dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}"),
            capture_output=True, text=True, check=True,
        )
        eligible = REFRESH.parse_policy(result.stdout)
        self.assertEqual(eligible, {"tool": ["2-r1", "2-r2"]})
        self.assertEqual(REFRESH.newest_common("tool", [eligible, {"tool": ["2-r1"]}]), "2-r1")
        with self.assertRaisesRegex(ValueError, "No current or newer version"):
            REFRESH.newest_common("tool", [eligible, {"tool": []}])

    def test_refresh_keeps_the_dockerfiles_and_manifest_identical(self):
        current = REFRESH.pins((ROOT / REFRESH.RUNTIME).read_text())
        versions = {name: [current[name], f"9-{name}-r1"] for name in self.names}
        changes = REFRESH.refresh(self.root, DIGEST, [versions, versions])
        self.assertEqual({subject for subject, _, _ in changes}, {*(f"wolfi-base in {path}" for path in REFRESH.IMAGES), *self.names})
        runtime = (self.root / REFRESH.RUNTIME).read_text()
        manifest = json.loads((self.root / REFRESH.MANIFEST).read_text())["runtimeImages"]
        self.assertEqual(manifest["base"], f"{REFRESH.BASE}@{DIGEST}")
        for path in REFRESH.IMAGES:
            prefix = "image=" if path == REFRESH.TEST_DIRECTORY else "FROM "
            self.assertIn(prefix + manifest["base"], (self.root / path).read_text())
        self.assertEqual(manifest["packages"], [f"{name}=9-{name}-r1" for name in self.names])
        self.assertEqual(REFRESH.pins(runtime), {name: f"9-{name}-r1" for name in self.names})

    def test_refresh_without_newer_versions_changes_nothing(self):
        runtime = (self.root / REFRESH.RUNTIME).read_text()
        current = REFRESH.BASE_PATTERN.search(runtime).group(0)
        for path in (REFRESH.SERVER, REFRESH.AUTHORING, REFRESH.WEB, REFRESH.TEST_DIRECTORY):
            image = self.root / path
            image.write_text(REFRESH.BASE_PATTERN.sub(current, image.read_text()))
        current = current.split("@")[1]
        before = {path: (self.root / path).read_text() for path in (*REFRESH.IMAGES, REFRESH.MANIFEST)}
        versions = {name: [version] for name, version in REFRESH.pins(before[REFRESH.RUNTIME]).items()}
        self.assertEqual(REFRESH.refresh(self.root, current, [versions]), [])
        self.assertEqual(before, {path: (self.root / path).read_text() for path in before})

    def test_refresh_covers_every_pinned_wolfi_base(self):
        pinned = subprocess.run(["git", "grep", "-lF", REFRESH.BASE + "@sha256:"], cwd=ROOT,
                                capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(sorted(map(Path, pinned)), sorted((*REFRESH.IMAGES, REFRESH.MANIFEST)))

    def test_workflow_commits_every_rewritten_file(self):
        workflow = (ROOT / ".github/workflows/wolfi-runtime-refresh.yml").read_text()
        for path in (*REFRESH.IMAGES, REFRESH.MANIFEST):
            self.assertIn(f"base64 -w0 {path})", workflow)
            self.assertIn(f'path: "{path}"', workflow)

    def test_refresh_rejects_a_malformed_digest(self):
        with self.assertRaises(ValueError):
            REFRESH.refresh(self.root, "latest", [{}])


class WolfiDispatchTests(unittest.TestCase):
    def test_retry_dispatches_only_missing_checks_for_the_unchanged_pull_request(self):
        workflow = (ROOT / ".github/workflows/wolfi-runtime-refresh.yml").read_text()
        step = workflow.split("      - name: Commit, open or reuse the pull request, and dispatch its checks\n", 1)[1]
        command = textwrap.dedent(step.split("        run: |\n", 1)[1])
        find_step = workflow.split("      - id: find\n", 1)[1].split("  base:\n", 1)[0]
        find_command = textwrap.dedent(find_step.split("        run: |\n", 1)[1])
        commit = "0" * 39 + "4"
        branch = "automation/wolfi-runtime-" + commit
        with tempfile.TemporaryDirectory() as directory:
            files = Path(directory)
            stub = files / "gh"
            stub.write_text(textwrap.dedent("""\
                #!/bin/bash
                set -euo pipefail
                case "$1 $2" in
                    'api repos/example/repo/git/commits/'*) printf '%040d\n' 1 ;;
                    'api repos/example/repo/git/blobs') printf '%040d\n' 2 ;;
                    'api repos/example/repo/git/trees')
                        jq -e '[.tree[].path] | sort == [
                            "TroveInfrastructure/authoring/Dockerfile",
                            "TroveInfrastructure/validator/manifest.json",
                            "TroveInfrastructure/validator/runtime/Dockerfile",
                            "TroveServer/Dockerfile",
                            "TroveServer/tools/test-directory/start.sh",
                            "TroveWeb/Dockerfile"
                        ]' >/dev/null
                        printf '%040d\n' 3
                        ;;
                    'api repos/example/repo/git/commits')
                        jq -e --arg base "$BASE_SHA" '.parents == [$base]' >/dev/null
                        printf '%040d\n' 4
                        ;;
                    'api repos/example/repo/git/refs')
                        [[ "$*" == *"ref=refs/heads/$CANDIDATE_BRANCH"* ]]
                        [[ "$*" == *"sha=$CANDIDATE_SHA"* ]]
                        touch "$RUNNER_TEMP/created-ref"
                        ;;
                    'pr create')
                        [[ "$*" == *"--head $CANDIDATE_BRANCH --base main"* ]]
                        touch "$RUNNER_TEMP/created-pr"
                        ;;
                    'api --paginate')
                        printf '[[{"number":123,"head":{"ref":"%s","sha":"%040d","repo":{"full_name":"example/repo"}},"base":{"ref":"%s","repo":{"full_name":"example/repo"}},"user":{"id":%d,"type":"%s"}}]]\\n' \
                          "$EXISTING_BRANCH" "${PR_SHA:-4}" "${PR_BASE:-main}" "${PR_AUTHOR_ID:-41898282}" "${PR_AUTHOR_TYPE:-Bot}"
                        ;;
                    'api repos/example/repo/rules/branches/'*)
                        if [ "${NO_RULES:-}" ]; then echo '[]'
                        else echo '[{"type":"update"},{"type":"deletion"}]'; fi
                        ;;
                    'api repos/example/repo/git/ref/heads/'*)
                        [[ "$2" == "repos/example/repo/git/ref/heads/$CANDIDATE_BRANCH" ]]
                        printf '%040d\\n' "${REF_SHA:-4}"
                        ;;
                    'api --method')
                        if [[ "$3" == POST && "$4" == repos/example/repo/actions/workflows/*/dispatches ]]; then
                            [[ "$*" == *"ref=$CANDIDATE_BRANCH"* ]]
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
                        printf '%040d %s workflow_dispatch\n' "${RUN_SHA:-4}" "$CANDIDATE_BRANCH"
                        ;;
                    'run list')
                        [[ " $* " == *" --commit $(printf '%040d' 4) --event workflow_dispatch "* ]]
                        [[ " $* " == *" --branch $CANDIDATE_BRANCH "* ]]
                        if grep -qx "$6" "$RUNNER_TEMP/started"; then echo 123; fi
                        ;;
                    *) echo "Unexpected gh invocation: $1 $2" >&2; exit 50 ;;
                esac
                """))
            stub.chmod(0o700)
            encoder = files / "base64"
            encoder.write_text("#!/bin/sh\nprintf placeholder\n")
            encoder.chmod(0o700)
            started = files / "started"
            started.touch()
            env = dict(os.environ, PATH=f"{files}:{os.environ['PATH']}", BRANCH_PREFIX="automation/wolfi-runtime-", EXISTING_BRANCH=branch, EXISTING_COMMIT=commit,
                       RUNNER_TEMP=str(files), GITHUB_STEP_SUMMARY=str(files / "summary"), REPOSITORY="example/repo",
                       BASE_SHA="0" * 39 + "1", DEFAULT_BRANCH="main", GITHUB_OUTPUT=str(files / "outputs"),
                       CANDIDATE_BRANCH=branch, CANDIDATE_SHA=commit, GITHUB_REF="refs/heads/main")

            def run_step(**overrides):
                return subprocess.run(["bash", "-c", command], cwd=ROOT, env=env | overrides,
                                      capture_output=True, text=True)

            found = subprocess.run(["bash", "-c", find_command], env=env, capture_output=True, text=True)
            self.assertEqual(found.returncode, 0, found.stderr)
            self.assertEqual((files / "outputs").read_text(), f"branch={branch}\ncommit={commit}\n")
            for override in (
                {"PR_BASE": "release"}, {"PR_SHA": "5"}, {"PR_AUTHOR_ID": "123", "PR_AUTHOR_TYPE": "User"},
                {"GITHUB_REF": "refs/heads/Main"},
            ):
                wrong_pr = subprocess.run(["bash", "-c", find_command], env=env | override,
                                          capture_output=True, text=True)
                self.assertNotEqual(wrong_pr.returncode, 0, wrong_pr.stderr)
            unprotected = run_step(NO_RULES="1")
            self.assertEqual(unprotected.returncode, 1, unprotected.stderr)
            wrong_case = run_step(GITHUB_REF="refs/heads/Main")
            self.assertEqual(wrong_case.returncode, 1, wrong_case.stderr)
            self.assertEqual(started.read_text(), "")

            first = run_step()
            self.assertEqual(first.returncode, 42, first.stderr)
            self.assertEqual(started.read_text().splitlines(), ["build-and-test.yml"])
            retry = run_step()
            self.assertEqual(retry.returncode, 0, retry.stderr)
            self.assertEqual(started.read_text().splitlines(), [
                "build-and-test.yml", "repository-standards.yml", "codeql.yml", "static-analysis.yml",
            ])
            self.assertFalse((files / "created-ref").exists())
            self.assertFalse((files / "created-pr").exists())
            self.assertEqual(run_step(REF_SHA="5").returncode, 1)
            started.write_text("")
            self.assertEqual(run_step(RUN_SHA="5").returncode, 1)
            self.assertEqual(started.read_text().splitlines(), ["build-and-test.yml"])
            started.write_text("")
            (files / "changes.md").write_text("Synthetic runtime update\n")
            rejected = run_step(EXISTING_BRANCH="", EXISTING_COMMIT="", NO_RULES="1")
            self.assertEqual(rejected.returncode, 1, rejected.stderr)
            self.assertFalse((files / "created-ref").exists())
            self.assertFalse((files / "created-pr").exists())
            self.assertEqual(started.read_text(), "")
            fresh = run_step(EXISTING_BRANCH="", EXISTING_COMMIT="")
            self.assertEqual(fresh.returncode, 0, fresh.stderr)
            self.assertTrue((files / "created-ref").exists())
            self.assertTrue((files / "created-pr").exists())
            self.assertEqual(len(started.read_text().splitlines()), 4)


if __name__ == "__main__":
    unittest.main()
