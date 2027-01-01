# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Keep credentials away from the self-hosted runners, which pull request jobs share and which keep their disks."""

import json
from pathlib import Path
import re
import unittest

import yaml


WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"
# GitHub-hosted labels. A self-hosted runner must never carry one of them.
HOSTED = {"ubuntu-24.04", "ubuntu-24.04-arm", "macos-26", "xcode-27"}


def jobs(workflows=None):
    """Every job with the environment variables of its workflow and the permissions that apply to it."""
    for name, workflow in workflows or [(path.name, yaml.safe_load(path.read_text())) for path in sorted(WORKFLOWS.glob("*.y*ml"))]:
        for key, job in workflow["jobs"].items():
            yield f"{name}: {key}", {**job, "inherited": workflow.get("env")}, job.get("permissions", workflow.get("permissions"))


def runners(job: dict) -> set[str]:
    """The labels a job can run on, or none for a called workflow of this repository, whose own jobs are checked."""
    if str(job.get("uses", "")).startswith("./"):
        return set()
    inputs = job.get("with", {})
    value = job.get("runs-on") or inputs.get("runsonlabels") or inputs.get("runs_on_labels") or "default"
    if value == "${{ matrix.runner }}":
        return {entry["runner"] for entry in job["strategy"]["matrix"]["include"]}
    lists = re.findall(r'\["[^\]]*"\]', value)
    # An expression can also select a label outside a list.
    found = {label for item in lists for label in json.loads(item)} | ({"self-hosted"} if "self-hosted" in value else set())
    return found or {value}


def strings(value: object):
    """Every decoded string of a YAML document, keys included."""
    if isinstance(value, dict):
        for key, item in value.items():
            yield from strings(key)
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, str):
        yield value


def credentials(job: dict, permissions: object) -> list[str]:
    """What a job could leak or misuse: an environment, a repository secret or a token that can write."""
    found = [f"{scope}: write" for scope, access in permissions.items() if access == "write"] if isinstance(permissions, dict) else ["permissions"]
    found += ["environment"] if "environment" in job else []
    # Any use of the secrets context counts, however it is written. Only the token of the run is
    # allowed, which is read-only unless the permissions above say otherwise.
    # A quoted string can contain the closing braces. Each decoded string is searched, so whitespace such as a tab or a line break
    # stays whitespace.
    expressions = " ".join(expression for text in strings(job) for expression in re.findall(r"\$\{\{(?:'[^']*'|[^'])*?\}\}", text))
    expressions = re.sub(r"\bsecrets\.GITHUB_TOKEN\b(?!-)", "", expressions)
    return found + (["secrets"] if "secrets" in job or re.search(r"\bsecrets\b", expressions, re.IGNORECASE) else [])


class RunnerIsolationTests(unittest.TestCase):
    def test_jobs_with_credentials_run_on_ephemeral_hosted_runners(self) -> None:
        checked = []
        for name, job, permissions in jobs():
            if credentials(job, permissions):
                with self.subTest(job=name):
                    self.assertLessEqual(runners(job), HOSTED)
                checked.append(name)
        for name in ("publish-images.yml: publish", "timescaledb-extension.yml: publish", "deploy.yml: deploy", "release.yml: publish",
                     "documentation.yml: deploy", "wolfi-runtime-refresh.yml: refresh", "build-and-test.yml: coverage"):
            self.assertIn(name, checked)

    def test_self_hosted_jobs_hold_only_a_read_only_token(self) -> None:
        checked = {}
        for name, job, permissions in jobs():
            if runners(job) <= HOSTED:
                continue
            checked[name] = job
            with self.subTest(job=name):
                self.assertEqual(credentials(job, permissions), [])
                for step in job.get("steps", []):
                    if step.get("uses", "").startswith("actions/checkout@"):
                        self.assertIs(step["with"]["persist-credentials"], False)
        self.assertEqual(set(checked), {f"build-and-test.yml: {name}" for name in ("api-macos", "ios", "ios-ui", "native-line-coverage")})

    def test_every_form_of_a_credential_is_found(self) -> None:
        def found(job: dict, **workflow: object) -> list[str]:
            base = {"permissions": {"contents": "read"}, "jobs": {"ios": {"runs-on": ["self-hosted"], **job}}, **workflow}
            [(_, merged, permissions)] = jobs([("fixture.yml", base)])
            return credentials(merged, permissions)

        for value in ("${{ secrets.EXAMPLE_TOKEN }}", "${{ secrets['EXAMPLE_TOKEN'] }}", '${{ secrets["EXAMPLE_TOKEN"] }}',
                      "${{ secrets[inputs.name] }}", "${{ toJSON(secrets) }}", "${{ SECRETS.EXAMPLE_TOKEN }}", "${{ secrets.GITHUB_TOKEN_2 }}",
                      "${{ secrets.GITHUB_TOKEN || secrets['EXAMPLE_TOKEN'] }}", "${{ '}}' && secrets['EXAMPLE_TOKEN'] }}",
                      "${{ 'it''s }}' && secrets.EXAMPLE_TOKEN }}",
                      # Whitespace as the workflow file writes it: an escaped tab, and a line break in a block scalar.
                      yaml.safe_load('TOKEN: "${{ \\tsecrets.EXAMPLE_TOKEN }}"')["TOKEN"],
                      yaml.safe_load("TOKEN: |\n  ${{\n  secrets.EXAMPLE_TOKEN }}\n")["TOKEN"]):
            with self.subTest(value=value):
                self.assertEqual(found({"steps": [{"env": {"TOKEN": value}}]}), ["secrets"])
                self.assertEqual(found({"env": {"TOKEN": value}}), ["secrets"])
                self.assertEqual(found({}, env={"TOKEN": value}), ["secrets"])
        self.assertEqual(found({"secrets": "inherit"}), ["secrets"])
        self.assertEqual(found({"environment": "dev"}), ["environment"])
        self.assertEqual(found({"permissions": {"packages": "write"}}), ["packages: write"])
        self.assertEqual(found({}, permissions=None), ["permissions"])
        self.assertEqual(found({"steps": [{"run": "bash scripts/check secrets", "env": {"TOKEN": "${{ secrets.GITHUB_TOKEN }}"}}]}), [])

    def test_a_label_outside_a_list_is_found(self) -> None:
        self.assertEqual(runners({"runs-on": """${{ inputs.hosted && fromJSON('["ubuntu-24.04"]') || 'self-hosted' }}"""}),
                         {"ubuntu-24.04", "self-hosted"})

    def test_jobs_behind_an_environment_restore_no_cache(self) -> None:
        # Jobs of other commits write the caches of the default branch.
        for name, job, _ in jobs():
            if "environment" in job:
                with self.subTest(job=name):
                    for step in job["steps"]:
                        self.assertNotIn("actions/cache", step.get("uses", ""))
                        self.assertNotIn("cache", step.get("with", {}))


if __name__ == "__main__":
    unittest.main()
