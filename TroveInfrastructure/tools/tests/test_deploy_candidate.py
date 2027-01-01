# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the workflow's deployment steps against a local instance, a Git history and a stand-in AWS CLI."""

import contextlib
import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import deploy_candidate  # noqa: E402
import set_aws_revision  # noqa: E402

REPOSITORY = Path(__file__).resolve().parents[3]


class Instance(http.server.ThreadingHTTPServer):
    """Answers the revision endpoint, the dashboard and the OpenID configuration."""

    def __init__(self):
        self.revisions = []
        self.missing = set()
        self.requests = []
        instance = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                instance.requests.append(self.path)
                if self.path in instance.missing:
                    self.send_error(404)
                    return
                if self.path == deploy_candidate.REVISION_PATH:
                    if not instance.revisions:
                        self.send_error(404)
                        return
                    revision = instance.revisions.pop(0) if len(instance.revisions) > 1 else instance.revisions[0]
                    body = json.dumps({"revision": revision}).encode()
                else:
                    body = b"{}"
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_address[1]}"


@contextlib.contextmanager
def instance():
    server = Instance()
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()


def git(directory, *arguments):
    return subprocess.run(["git", "-C", str(directory), *arguments], capture_output=True, text=True,
                          check=True).stdout.strip()


def commit(directory, path, content):
    file = Path(directory) / path
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(content)
    git(directory, "add", path)
    git(directory, "-c", "user.name=Test", "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false",
        "commit", "--quiet", "--message", path)
    return git(directory, "rev-parse", "HEAD")


def candidate(directory, revision):
    images = {component: {"repository": repository, "digest": "sha256:" + str(index + 1) * 64,
                          "platforms": {"amd64": "sha256:" + "5" * 64, "arm64": "sha256:" + "6" * 64}}
              for index, (component, repository) in enumerate(set_aws_revision.CANDIDATE.values())}
    path = Path(directory) / f"candidate-{revision}.json"
    path.write_text(json.dumps({"schemaVersion": 1, "sourceRevision": revision, "run": "1", "attempt": "1",
                                "tag": f"sha-{revision}-1-1", "validatorIdentity": "sha256:" + "7" * 64,
                                "images": images}))
    return str(path)


class DeployCandidateTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        repository = Path(self.directory.name) / "repository"
        repository.mkdir()
        git(repository, "init", "--quiet")
        self.base = commit(repository, "README.md", "base")
        self.main = commit(repository, "TroveServer/Sources/TroveServer/App/main.swift", "main")
        self.later = commit(repository, "TroveWeb/index.html", "later")
        self.schema = commit(repository, "TroveServer/Sources/TroveServer/Migrations/Postgres/Create.swift", "schema")
        git(repository, "checkout", "--quiet", "-b", "feature", self.main)
        self.feature = commit(repository, "TroveInfrastructure/apps/base/feature.yaml", "feature")
        self.operator = commit(repository, "TroveInfrastructure/database-operator/job.yaml", "job")
        previous = Path.cwd()
        os.chdir(repository)
        self.addCleanup(os.chdir, previous)

    def plan(self, revision, served, **options):
        with instance() as server:
            server.revisions = [served] if served else []
            return deploy_candidate.plan(candidate(self.directory.name, revision), revision, server.url,
                                         attempts=2, interval=0.01, **options)

    def test_deploys_a_descendant_or_a_diverged_commit_without_a_schema_change(self):
        action, request = self.plan(self.later, self.main)
        self.assertEqual(action, "deploy")
        self.assertEqual(set(request), {"revision", "images", "validatorIdentity"})
        self.assertEqual(request["validatorIdentity"], "sha256:" + "7" * 64)
        self.assertEqual(request["revision"], self.later)
        self.assertEqual(request["images"]["validator"], {"repository": "ghcr.io/schmiedmayerlab/trove-fhir-validator",
                                                          "digest": "sha256:" + "3" * 64})
        # A main commit replaces a deployed feature-branch commit, and the other way around.
        self.assertEqual(self.plan(self.later, self.feature)[0], "deploy")
        self.assertEqual(self.plan(self.feature, self.later)[0], "deploy")

    def test_only_verifies_the_deployed_commit(self):
        self.assertEqual(self.plan(self.later, self.later)[0], "verify")

    def test_a_first_deployment_by_the_operator_is_verified_without_invoking_the_function(self):
        # Before the operator command, the instance does not answer and the workflow stops at the plan step.
        with self.assertRaisesRegex(deploy_candidate.Stop, "operator command under Revision and Image Digests"):
            self.plan(self.later, None)
        # After it, a run for the same commit only polls and smoke-checks.
        action, _ = self.plan(self.later, self.later)
        self.assertEqual(action, "verify")
        with instance() as server:
            server.revisions = [self.later]
            deploy_candidate.verify(self.later, server.url, timeout=1, interval=0.01)

    def test_refuses_an_ancestor_of_the_deployed_commit(self):
        # A manual run that asks for an earlier commit fails and names the operator step.
        with self.assertRaisesRegex(deploy_candidate.Stop, "ancestor of the deployed commit.*Revision and Image Digests"):
            self.plan(self.main, self.later)

    def test_skips_a_push_whose_newer_successor_deployed_first(self):
        with instance() as server:
            server.revisions = [self.later]
            action, _ = deploy_candidate.plan(candidate(self.directory.name, self.main), self.main, server.url,
                                              attempts=1, interval=0, skip_earlier=True)
        self.assertEqual(action, "skip")

    def test_stops_on_a_schema_difference(self):
        for revision, deployed in ((self.schema, self.later), (self.operator, self.feature), (self.schema, self.operator)):
            with self.subTest(revision=revision, deployed=deployed):
                with self.assertRaisesRegex(deploy_candidate.Stop, "run_aws_procedure.py"):
                    self.plan(revision, deployed)

    def test_stops_on_a_change_that_only_the_cluster_configuration_delivers(self):
        template = "TroveInfrastructure/terraform/aws-cluster/site-patches.yaml.tftpl"
        first = commit(Path.cwd(), template, "patch: one")
        unchanged = commit(Path.cwd(), "TroveInfrastructure/apps/base/feature.yaml", "other")
        changed = commit(Path.cwd(), template, "patch: two")
        # An unchanged template and the deployed commit itself need no operator.
        self.assertEqual(self.plan(unchanged, first)[0], "deploy")
        self.assertEqual(self.plan(changed, changed)[0], "verify")
        for options in ({}, {"skip_earlier": True}):
            with self.subTest(options=options), \
                    self.assertRaisesRegex(deploy_candidate.Stop, f"{template}.*Changed Cluster Configuration in"):
                self.plan(changed, unchanged, **options)
        # A change that is undone again is not one.
        self.assertEqual(self.plan(commit(Path.cwd(), template, "patch: one"), unchanged)[0], "deploy")
        for path in deploy_candidate.CLUSTER_ROOT_PATHS:
            deployed = git(Path.cwd(), "rev-parse", "HEAD")
            with self.subTest(path=path), self.assertRaisesRegex(deploy_candidate.Stop, path):
                self.plan(commit(Path.cwd(), path, "changed"), deployed)
        # Both reasons are named, because the operator needs both steps.
        deployed = git(Path.cwd(), "rev-parse", "HEAD")
        commit(Path.cwd(), template, "patch: three")
        both = commit(Path.cwd(), "TroveInfrastructure/database-operator/job.yaml", "both")
        with self.assertRaisesRegex(deploy_candidate.Stop, "run_aws_procedure.py.*Changed Cluster Configuration"):
            self.plan(both, deployed)

    def test_of_the_setup_tool_only_the_chart_version_counts(self):
        path = deploy_candidate.CHART_VERSION_PATH
        deployed = commit(Path.cwd(), path, 'ARGOCD_CHART_VERSION = "1.0.0"\nother = 1\n')
        self.assertEqual(self.plan(commit(Path.cwd(), path, 'ARGOCD_CHART_VERSION = "1.0.0"\nother = 2\n'), deployed)[0], "deploy")
        with self.assertRaisesRegex(deploy_candidate.Stop, path):
            self.plan(commit(Path.cwd(), path, 'ARGOCD_CHART_VERSION = "1.1.0"\nother = 2\n'), deployed)

    def test_the_checked_paths_are_the_files_that_the_cluster_configuration_embeds(self):
        directory = REPOSITORY / "TroveInfrastructure/terraform/aws-cluster"
        embedded, readers = set(), set()
        for source in directory.glob("*.tf"):
            calls = re.findall(r'\b(?:templatefile|file[a-z0-9]*)\(\s*("[^"]+")?', source.read_text())
            for call in calls:
                path = call.strip('"').replace("${local.repository}", str(directory / "../..")).replace("${path.module}", str(directory))
                self.assertTrue(Path(path).is_file(), f"{source.name} embeds an unknown file: {call}")
                embedded.add(str(Path(path).resolve().relative_to(REPOSITORY)))
                readers.add(str(source.relative_to(REPOSITORY)))
        self.assertEqual(embedded | readers, {*deploy_candidate.CLUSTER_ROOT_PATHS, deploy_candidate.CHART_VERSION_PATH})
        self.assertRegex((REPOSITORY / deploy_candidate.CHART_VERSION_PATH).read_text(), r"(?m)^ARGOCD_CHART_VERSION =")

    def test_stops_when_the_instance_does_not_report_its_revision(self):
        with self.assertRaisesRegex(deploy_candidate.Stop, "does not report its revision.*Revision and Image Digests"):
            self.plan(self.later, None)
        with instance() as server:
            server.revisions = ["main"]
            with self.assertRaisesRegex(deploy_candidate.Stop, "does not report its revision"):
                deploy_candidate.plan(candidate(self.directory.name, self.later), self.later, server.url,
                                      attempts=1, interval=0)

    def test_asks_again_before_deciding_that_the_instance_does_not_answer(self):
        with instance() as server:
            server.missing = {deploy_candidate.REVISION_PATH}
            threading.Timer(0.1, lambda: server.missing.clear()).start()
            server.revisions = [self.main]
            action, _ = deploy_candidate.plan(candidate(self.directory.name, self.later), self.later, server.url,
                                              attempts=50, interval=0.01)
            self.assertEqual(action, "deploy")
            self.assertGreater(server.requests.count(deploy_candidate.REVISION_PATH), 1)

    def test_stops_on_another_candidate_or_an_unknown_deployed_commit(self):
        with instance() as server:
            server.revisions = [self.main]
            with self.assertRaisesRegex(deploy_candidate.Stop, "is not"):
                deploy_candidate.plan(candidate(self.directory.name, self.main), self.later, server.url,
                                      attempts=1, interval=0)
        with self.assertRaisesRegex(deploy_candidate.Stop, "cannot be fetched"):
            self.plan(self.later, "f" * 40)

    def test_polls_until_the_commit_serves_and_runs_the_smoke_check(self):
        with instance() as server:
            server.revisions = [self.main, self.main, self.later]
            deploy_candidate.verify(self.later, server.url, timeout=5, interval=0.01)
            self.assertEqual(server.requests[-4:], [deploy_candidate.REVISION_PATH, deploy_candidate.DASHBOARD_PATH,
                                                    "/auth/realms/trove/.well-known/openid-configuration",
                                                    "/auth/realms/trove-researchers/.well-known/openid-configuration"])
            for path in deploy_candidate.OPENID_CONFIGURATION_PATHS:
                server.missing = {path}
                with self.assertRaisesRegex(deploy_candidate.Stop, "Smoke check failed"):
                    deploy_candidate.verify(self.later, server.url, timeout=5, interval=0.01)
            server.missing = set()
            server.revisions = [self.main]
            with self.assertRaisesRegex(deploy_candidate.Stop, "does not serve"):
                deploy_candidate.verify(self.later, server.url, timeout=0.05, interval=0.01)


FAKE_AWS = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    behavior = os.environ["FAKE_AWS_BEHAVIOR"]
    if behavior == "unfinished" and len(open(os.environ["FAKE_AWS_LOG"]).readlines()) == 2:
        behavior = "deployed"
    with open(os.environ["FAKE_AWS_LOG"], "a") as log:
        request = json.load(open(sys.argv[sys.argv.index("--payload") + 1].removeprefix("fileb://")))
        log.write(json.dumps({{"arguments": sys.argv[1:], "attempts": os.environ.get("AWS_MAX_ATTEMPTS"), "payload": request}}) + "\\n")
    if behavior == "throttled":
        sys.exit("An error occurred (TooManyRequestsException): Rate Exceeded.")
    if behavior == "refused":
        json.dump({{"errorMessage": "The web digest: placeholder.", "errorType": "Refused"}}, open(sys.argv[-1], "w"))
        print(json.dumps({{"StatusCode": 200, "FunctionError": "Unhandled"}}))
    elif behavior == "unfinished":
        assert request["confirmOnly"] is True
        json.dump({{"errorMessage": "The sync has not completed.", "errorType": "Unfinished"}}, open(sys.argv[-1], "w"))
        print(json.dumps({{"StatusCode": 200, "FunctionError": "Unhandled"}}))
    else:
        json.dump({{"previousRevision": "1" * 40, "revision": request["revision"]}}, open(sys.argv[-1], "w"))
        print(json.dumps({{"StatusCode": 200}}))
    """)


class InvokeTests(unittest.TestCase):
    # Distinct digests, so a request that loses or swaps one is found.
    REQUEST = {"revision": "2" * 40, "validatorIdentity": "sha256:" + "9" * 64,
               "images": {component: {"repository": repository, "digest": "sha256:" + str(index) * 64}
                          for index, (component, repository) in enumerate(set_aws_revision.CANDIDATE.values(), 3)}}

    @staticmethod
    def fake_aws(directory, behavior):
        """The environment that puts the fake aws first on the path, and its log."""
        aws = Path(directory) / "aws"
        aws.write_text(FAKE_AWS.format(python=sys.executable))
        aws.chmod(0o755)
        log = Path(directory) / "log"
        log.touch()
        return {"PATH": f"{directory}:{os.environ['PATH']}", "FAKE_AWS_LOG": str(log), "FAKE_AWS_BEHAVIOR": behavior}, log

    def command(self, behavior, *arguments):
        """Run the command line as the Deploy workflow does and return its process and the calls of aws."""
        with tempfile.TemporaryDirectory() as directory:
            environment, log = self.fake_aws(directory, behavior)
            request = Path(directory) / "request.json"
            request.write_text(json.dumps(self.REQUEST))
            process = subprocess.run(
                [sys.executable, "-B", str(Path(deploy_candidate.__file__)), *arguments, "--function", "trove-dev-deploy",
                 "--request", str(request)], env={**os.environ, **environment}, capture_output=True, text=True, timeout=60)
            return process, [json.loads(line) for line in log.read_text().splitlines()]

    def invoke(self, behavior, call=deploy_candidate.invoke):
        with tempfile.TemporaryDirectory() as directory:
            environment, log = self.fake_aws(directory, behavior)
            request = json.loads(json.dumps(self.REQUEST))
            original = dict(os.environ)
            os.environ.update(environment)
            try:
                return call("trove-dev-deploy", request), [
                    json.loads(line) for line in log.read_text().splitlines()]
            except deploy_candidate.Stop as error:
                return error, [json.loads(line) for line in log.read_text().splitlines()]
            finally:
                os.environ.clear()
                os.environ.update(original)

    def test_invokes_the_function_once_and_returns_its_result(self):
        result, calls = self.invoke("deployed")
        self.assertEqual(result, {"previousRevision": "1" * 40, "revision": "2" * 40})
        self.assertEqual(len(calls), 1)
        arguments = calls[0]["arguments"]
        self.assertEqual(arguments[:4], ["lambda", "invoke", "--function-name", "trove-dev-deploy"])
        self.assertEqual(calls[0]["attempts"], "1")
        self.assertEqual(calls[0]["payload"], self.REQUEST)

    def test_waits_a_bounded_time_for_the_confirmation_of_the_images(self):
        def confirm(timeout):
            return lambda function, request: deploy_candidate.confirm(function, request, timeout, interval=0.01)
        result, calls = self.invoke("unfinished", confirm(60))
        self.assertIsNone(result)
        # Every question carries the complete request of the release.
        self.assertEqual([call["payload"] for call in calls], [self.REQUEST | {"confirmOnly": True}] * 3)
        result, calls = self.invoke("unfinished", confirm(0))
        self.assertIn("The sync has not completed.", str(result))
        self.assertEqual(len(calls), 1)
        # Any other refusal ends the wait, for example other digests.
        result, calls = self.invoke("refused", confirm(60))
        self.assertIn("The web digest: placeholder.", str(result))
        self.assertEqual(len(calls), 1)

    def test_the_command_fails_on_a_refusal_and_after_the_wait(self):
        # The workflow step fails only through the exit status of the process.
        process, calls = self.command("deployed", "confirm", "--timeout", "0")
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual([call["payload"] for call in calls], [self.REQUEST | {"confirmOnly": True}])
        for behavior, arguments, message in (("unfinished", ("confirm", "--timeout", "0"), "The sync has not completed."),
                                             ("refused", ("confirm", "--timeout", "60"), "The web digest: placeholder."),
                                             ("refused", ("invoke",), "The web digest: placeholder."),
                                             ("throttled", ("invoke",), "Budget Controls")):
            with self.subTest(behavior=behavior, command=arguments[0]):
                process, calls = self.command(behavior, *arguments)
                self.assertNotEqual(process.returncode, 0)
                self.assertIn(message, process.stderr)
                self.assertEqual(len(calls), 1)

    def test_reports_a_refusal_and_a_blocked_function(self):
        result, _ = self.invoke("refused")
        self.assertIsInstance(result, deploy_candidate.Stop)
        self.assertIn("The web digest: placeholder.", str(result))
        result, _ = self.invoke("throttled")
        self.assertIsInstance(result, deploy_candidate.Stop)
        self.assertIn("Budget Controls", str(result))


if __name__ == "__main__":
    unittest.main()
