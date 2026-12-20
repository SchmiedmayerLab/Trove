# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the AWS mocks in disposable copies, and prove the original destroy guards."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


INFRASTRUCTURE = Path(__file__).resolve().parents[1]
AWS = INFRASTRUCTURE / "terraform/aws"
AWS_PATH = Path("terraform/aws")
GUARDRAILS = AWS_PATH / "tests/guardrails.tftest.hcl"
NEGATIVE_FIXTURE = AWS_PATH / "tests/negative/persistent_destroy.tftest.hcl"
LOCK_FILE = AWS_PATH / ".terraform.lock.hcl"
TOOLS = {Path("tools/deploy_function.py"), Path("tools/set_aws_revision.py")}
REQUIRED_INPUTS = {GUARDRAILS, NEGATIVE_FIXTURE, LOCK_FILE, *TOOLS}
NEGATIVE_TEST_FILE = "tests/persistent_destroy.tftest.hcl"
NEGATIVE_TEST_RUN = "destroy_protected_environment"
NEGATIVE_CLEANUP_MESSAGE = (
    f"OpenTofu left some resources in state after executing {NEGATIVE_TEST_FILE}/{NEGATIVE_TEST_RUN}, "
    "these left-over resources can be viewed by reading the statefile written to disk(errored_test.tfstate) "
    "and they need to be cleaned up manually:"
)
PERSISTENT_RESOURCES = {
    f"{kind}.{name}"
    for kind in (
        "aws_s3_bucket", "aws_s3_bucket_public_access_block",
        "aws_s3_bucket_server_side_encryption_configuration", "aws_s3_bucket_policy",
    )
    for name in ("artifacts", "backups")
} | {
    "aws_s3_bucket_versioning.backups",
    "aws_s3_bucket_lifecycle_configuration.backups",
    "aws_secretsmanager_secret.deployment",
    "aws_secretsmanager_secret.inference_provider_key",
}
DEPLOYMENT_SECRETS = {
    "server-db-credentials", "server-runtime-db-credentials", "server-cleanup-db-credentials",
    "keycloak-db-credentials", "keycloak-admin-credentials", "server-credentials",
    "source-identity-keyring", "identity-provider-credentials", "inference-keyring", "directory-credentials",
}
PERSISTENT_INSTANCES = (PERSISTENT_RESOURCES - {"aws_secretsmanager_secret.deployment"}) | {
    f'aws_secretsmanager_secret.deployment["{name}"]' for name in DEPLOYMENT_SECRETS
}


def verify_guards(source):
    resources = {}
    for filename in ("storage.tf", "secrets.tf"):
        resources.update({
            f"{kind}.{name}": body for kind, name, body in re.findall(
                r'^resource "([a-z0-9_]+)" "([a-z_]+)" \{\n(.*?)^\}',
                (source / filename).read_text(), re.MULTILINE | re.DOTALL)
        })
    if set(resources) != PERSISTENT_RESOURCES:
        raise RuntimeError("The persistent resource addresses differ from the reviewed inventory.")
    for address, body in resources.items():
        if not re.search(r"(?m)^  lifecycle \{\n    prevent_destroy = true\n  \}$", body):
            raise RuntimeError(f"Missing literal destroy guard on {address}.")


def indexed_files():
    tracked = subprocess.check_output(["git", "-C", str(INFRASTRUCTURE), "ls-files", "-z"], text=True)
    return {Path(filename) for filename in tracked.split("\0") if filename}


def prepare_fixture(directory, *, negative):
    # Copy only indexed configuration and explicit test inputs. Local overrides,
    # backend configuration, variable values and state never enter a fixture.
    indexed = indexed_files()
    missing = REQUIRED_INPUTS - indexed
    if missing:
        raise RuntimeError(f"Test inputs are missing from the Git index: {', '.join(map(str, sorted(missing)))}")
    configuration = {path for path in indexed if path.is_relative_to(AWS_PATH) and path.suffix == ".tf"}
    inputs = configuration | REQUIRED_INPUTS
    for path in inputs:
        source = INFRASTRUCTURE / path
        if not source.is_file() or source.is_symlink() or not source.resolve().is_relative_to(INFRASTRUCTURE):
            raise RuntimeError(f"Test input is not a regular indexed file: {path}")

    fixture = directory / "TroveInfrastructure"
    config = fixture / AWS_PATH
    for path in sorted(configuration | {LOCK_FILE} | TOOLS):
        destination = fixture / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(INFRASTRUCTURE / path, destination)
    (config / ".terraform").mkdir()  # Local deployment-function archive output.
    verify_guards(config)
    (config / "tests").mkdir()
    if negative:
        guardrails = (INFRASTRUCTURE / GUARDRAILS).read_text()
        first_run = re.search(r'^run "', guardrails, re.MULTILINE)
        if not first_run:
            raise RuntimeError("Guardrail mock configuration has no test runs.")
        # Reuse exactly the provider mocks, overrides and variables of the
        # ordinary test. Destroy planning can evaluate unrelated runtime fields.
        negative_test = guardrails[:first_run.start()] + (INFRASTRUCTURE / NEGATIVE_FIXTURE).read_text()
        if len(re.findall(r'^run "', negative_test, re.MULTILINE)) != 1:
            raise RuntimeError("The destroy fixture must have exactly one test run.")
        (config / NEGATIVE_TEST_FILE).write_text(negative_test)
    else:
        shutil.copyfile(INFRASTRUCTURE / GUARDRAILS, fixture / GUARDRAILS)
        # The override exists exclusively in the disposable positive fixture.
        # All other attributes, resources and assertions remain unmodified.
        override = "\n".join(
            f'resource "{kind}" "{name}" {{\n  lifecycle {{\n    prevent_destroy = false\n  }}\n}}\n'
            for kind, name in (address.split(".") for address in sorted(PERSISTENT_RESOURCES))
        )
        (config / "mock_cleanup_override.tf").write_text(override)
    return config


def verify_test_result(events, returncode, expected_runs, *, negative, errored_state, stderr_present):
    if stderr_present:
        raise RuntimeError("Mocked tests emitted unexpected stderr.")
    summaries = [event["test_summary"] for event in events if event.get("type") == "test_summary"]
    if (expected_runs <= 0 or len(summaries) != 1 or summaries[0]["status"] != "pass" or
            summaries[0]["passed"] != expected_runs or
            any(summaries[0][key] for key in ("failed", "errored", "skipped"))):
        raise RuntimeError(f"Mocked test assertions did not all pass: {summaries}")

    errors = []
    cleanups = []
    for event in events:
        kind = event.get("type")
        level = event.get("@level", event.get("level"))
        diagnostic_error = kind == "diagnostic" and event["diagnostic"]["severity"] == "error"
        diagnostic_warning = kind == "diagnostic" and event["diagnostic"]["severity"] == "warning"
        if kind == "test_cleanup":
            cleanups.append(event)
        if diagnostic_warning or level in ("warn", "warning"):
            if (not negative or not diagnostic_warning or event.get("@level") != "warn" or
                    event.get("@testfile") != NEGATIVE_TEST_FILE or event.get("@testrun") != NEGATIVE_TEST_RUN or
                    event["diagnostic"]["summary"] not in (
                        "Resource targeting is in effect", "Applied changes may be incomplete")):
                raise RuntimeError(f"Unexpected warning-level test event: {kind}")
            continue
        if level not in ("error", "fatal", "panic") and not diagnostic_error:
            continue
        if (not negative or event.get("@level") != "error" or event.get("@testfile") != NEGATIVE_TEST_FILE or
                event.get("@testrun") != NEGATIVE_TEST_RUN):
            raise RuntimeError(f"Unexpected error-level test event: {kind}")
        if diagnostic_error:
            errors.append(event["diagnostic"])
        elif kind != "test_cleanup" or event.get("@message") != NEGATIVE_CLEANUP_MESSAGE:
            raise RuntimeError(f"Unexpected error-level test event: {kind}")

    leftovers = [resource["instance"] for event in cleanups for resource in event["test_cleanup"]["failed_resources"]]
    if not negative:
        if returncode != 0 or leftovers or errored_state:
            raise RuntimeError("Mocked guardrails did not complete with clean teardown.")
        return

    # OpenTofu 1.13.9 can return zero and report passing assertions while
    # emitting teardown errors and saving failed test state. Check the actual
    # diagnostics. A protected dependent can stop the destroy walk before
    # OpenTofu reports its protected dependencies. The static guards and the
    # exact retained inventory establish protection for every address.
    refused = []
    for error in errors:
        match = re.fullmatch(
            r"Resource instance (.+) has prevent_destroy set, but the plan calls for it to be destroyed\.\n\n"
            r"To proceed, either disable prevent_destroy for this resource or exclude instances of this resource from this round using:\n"
            r'    -exclude="([^"]+)"', error["detail"])
        if (error["summary"] != "Resource instance cannot be destroyed" or not match or
                match.group(2) != match.group(1).split("[", 1)[0]):
            raise RuntimeError(f"Unexpected negative-test error: {error['summary']}")
        refused.append(match.group(1))
    if (returncode not in (0, 1) or not errored_state or len(cleanups) != 1 or cleanups[0].get("@level") != "error" or
            not refused or len(set(refused)) != len(refused) or not set(refused) <= PERSISTENT_INSTANCES or
            sorted(leftovers) != sorted(PERSISTENT_INSTANCES)):
        raise RuntimeError(f"Destroy refusals or retained mock instances differ from the inventory: {refused}, {leftovers}")


def run_fixture(directory, plugin_dir, *, negative):
    config = prepare_fixture(directory, negative=negative)
    args = ["tofu", f"-chdir={config}"]
    # Use only the local plugin mirror. Neither the test process nor the AWS
    # provider receives the caller's credentials, site variables or CLI config.
    env = {
        "PATH": os.environ["PATH"],
        "TMPDIR": str(directory.parent),
        "TF_DATA_DIR": str(directory / "tofu-data"),
        "TF_CLI_CONFIG_FILE": os.devnull,
        "TF_IN_AUTOMATION": "1",
        "CHECKPOINT_DISABLE": "1",
        "AWS_EC2_METADATA_DISABLED": "true",
        "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
        "AWS_CONFIG_FILE": os.devnull,
    }
    with (directory / "init.log").open("w") as log:
        subprocess.run(args + ["init", "-backend=false", "-lockfile=readonly", f"-plugin-dir={plugin_dir}", "-no-color"],
                       env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
    with (directory / "test.jsonl").open("w") as log, (directory / "test.stderr").open("w") as err:
        result = subprocess.run(args + ["test", "-json"], env=env, stdout=log, stderr=err)
    events = [json.loads(line) for line in (directory / "test.jsonl").read_text().splitlines() if line.strip()]
    expected_runs = sum(len(re.findall(r'^run "', path.read_text(), re.MULTILINE))
                        for path in (config / "tests").glob("*.tftest.hcl"))
    verify_test_result(events, result.returncode, expected_runs, negative=negative,
                       errored_state=any(directory.rglob("errored_test.tfstate*")),
                       stderr_present=(directory / "test.stderr").stat().st_size != 0)
    if negative:
        print(f"Protected destroy refused; all {len(PERSISTENT_INSTANCES)} mock instances retained.", flush=True)
    else:
        print(f"{expected_runs} mocked AWS guardrail runs passed with clean teardown.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plugin-dir", type=Path, default=AWS / ".terraform/providers",
                        help="Local initialized provider mirror (no downloads).")
    args = parser.parse_args()
    plugin_dir = args.plugin_dir.resolve()
    if not plugin_dir.is_dir():
        parser.error(f"Provider mirror is missing: {plugin_dir}")
    verify_guards(AWS)
    directory = Path(tempfile.mkdtemp(prefix="trove-aws-"))
    try:
        run_fixture(directory / "guardrails", plugin_dir, negative=False)
        run_fixture(directory / "destroy", plugin_dir, negative=True)
    except (RuntimeError, subprocess.CalledProcessError, OSError, ValueError, KeyError) as error:
        print(f"AWS mock tests failed: {error}\nIsolated fixture and logs: {directory}", flush=True)
        return 1
    # Expected negative-test state is synthetic and belongs to this temporary
    # directory. Remove it after its exact destroy refusals have been verified.
    shutil.rmtree(directory)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
