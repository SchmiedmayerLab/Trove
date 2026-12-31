# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Deploy a published candidate to an AWS environment from GitHub Actions.

The deploy workflow (.github/workflows/deploy.yml) runs three steps:

    plan    Read the candidate, ask the instance which commit it serves, and
            decide: deploy, only verify the commit that already serves, or stop.
    invoke  Invoke the deployment function with the commit and the four digests.
    verify  Poll until the instance serves the commit, then run the smoke check.

The instance reports its build revision at REVISION_PATH, without
authentication, as a JSON object whose "revision" is the full lowercase commit
hash, for example {"revision": "0123...cdef"}. The server implements this
contract.

The workflow never contacts the Kubernetes API; only the function does.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))
import set_aws_revision  # noqa: E402

REVISION_PATH = "/api/v0/revision"
DASHBOARD_PATH = "/"
# The OpenID configuration of the participant realm and of the researcher realm.
OPENID_CONFIGURATION_PATHS = tuple(f"/auth/realms/{realm}/.well-known/openid-configuration" for realm in ("trove", "trove-researchers"))
# Sources of the database schema: the server's migrations and the schema Job.
SCHEMA_PATHS = ("TroveServer/Sources/TroveServer/Migrations", "TroveInfrastructure/database-operator")
# Sources of the Argo CD release, its project and the root Application, which only an apply of terraform/aws-cluster
# delivers. Of CHART_VERSION_PATH it reads one line, the version of the Argo CD chart.
CLUSTER_ROOT_PATHS = tuple(f"TroveInfrastructure/{path}" for path in (
    "terraform/aws-cluster/site-patches.yaml.tftpl", "terraform/aws-cluster/site.tf", "terraform/aws-cluster/argocd.tf",
    "argocd-apps/aws/root-app.yaml", "argocd-apps/aws/project.yaml",
    "bootstrap/helm-values/base.yaml", "bootstrap/helm-values/aws.yaml"))
CHART_VERSION_PATH = "TroveInfrastructure/tools/setup.py"
TIMEOUT = 15

FIRST_DEPLOYMENT = ("The instance does not report its revision at {url}. "
                    "Deploy with the operator command under Revision and Image Digests in TroveInfrastructure/AWS.md.")
EARLIER_COMMIT = ("{revision} is an ancestor of the deployed commit {deployed}. Returning to an earlier commit is the "
                  "operator command under Revision and Image Digests in TroveInfrastructure/AWS.md.")
SCHEMA_CHANGE = ("The database schema differs between the deployed commit {deployed} and {revision} in {paths}. "
                 "Reset the development environment with tools/run_aws_procedure.py as described under "
                 "Development Database Reset in TroveInfrastructure/AWS.md, then run the deployment again.")
CLUSTER_ROOT_CHANGE = ("The cluster configuration differs between the deployed commit {deployed} and {revision} in {paths}. "
                       "The deployment function does not deliver it. Follow Changed Cluster Configuration in "
                       "TroveInfrastructure/AWS.md.")


class Stop(Exception):
    """The deployment stops; the message names what to do."""


class Unfinished(Stop):
    """The function found these digests, but their sync has not completed."""


def get(url: str) -> bytes:
    """The body of a 200 answer, over TLS with a certificate valid for the host for an https URL."""
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"Accept": "application/json"}),
                                    timeout=TIMEOUT) as response:
            if response.status != 200:
                raise Stop(f"{url} answered {response.status}.")
            return response.read(1024 * 1024)
    except urllib.error.HTTPError as error:
        error.close()
        raise Stop(f"{url} answered {error.code}.") from None


def served_revision(base_url: str) -> str:
    """The commit the instance reports, by the revision endpoint contract."""
    value = json.loads(get(base_url + REVISION_PATH))
    revision = value.get("revision") if isinstance(value, dict) else None
    if not isinstance(revision, str) or re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        raise ValueError(f"{base_url + REVISION_PATH} does not report a commit hash.")
    return revision


def function_request(candidate_path: str, revision: str) -> dict:
    """The deployment function's request from the publication evidence of this commit."""
    evidence = json.loads(Path(candidate_path).read_text())
    if not isinstance(evidence, dict) or evidence.get("sourceRevision") != revision:
        raise Stop(f"The published candidate is not {revision}.")
    try:
        _, digests, validator_identity = set_aws_revision.candidate(candidate_path)
    except (ValueError, argparse.ArgumentTypeError) as error:
        raise Stop(f"The published candidate is malformed: {error}") from None
    return {"revision": revision,
            "images": {component: {"repository": repository, "digest": digests[name]}
                       for name, (component, repository) in set_aws_revision.CANDIDATE.items()},
            "validatorIdentity": validator_identity}


def git(*arguments: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *arguments], capture_output=True, text=True, check=check)


def has_commit(revision: str) -> bool:
    return git("cat-file", "-e", f"{revision}^{{commit}}", check=False).returncode == 0


def deployed_revision(base_url: str, attempts: int, interval: float) -> str:
    """The served commit, asking a few times over about a minute before deciding the instance does not answer."""
    for attempt in range(attempts):
        try:
            return served_revision(base_url)
        except (OSError, ValueError, Stop) as error:
            print(f"{base_url + REVISION_PATH}: {error}")
            if attempt + 1 < attempts:
                time.sleep(interval)
    raise Stop(FIRST_DEPLOYMENT.format(url=base_url + REVISION_PATH))


def changed_files(deployed: str, revision: str, paths: tuple[str, ...], *options: str) -> list[str]:
    return git("diff", "--name-only", "--no-renames", *options, deployed, revision, "--", *paths).stdout.splitlines()


def plan(candidate_path: str, revision: str, base_url: str, attempts: int = 5, interval: float = 15,
         skip_earlier: bool = False) -> tuple[str, dict]:
    """Return ("deploy", request), ("verify", request) or ("skip", request), or raise Stop.

    With skip_earlier, set for pushes, an ancestor of the deployed commit is
    skipped: a later push deployed first, so the newer commit already runs.
    """
    request = function_request(candidate_path, revision)
    deployed = deployed_revision(base_url, attempts, interval)
    print(f"The instance serves {deployed}.")
    if deployed == revision:
        print(f"{revision} is deployed; only verifying it.")
        return "verify", request
    if not has_commit(revision):
        raise Stop(f"{revision} is not in this checkout.")
    if not has_commit(deployed) and git("fetch", "--no-tags", "--quiet", "origin", deployed, check=False).returncode != 0:
        raise Stop(f"The deployed commit {deployed} cannot be fetched, so its schema and cluster configuration cannot be compared. "
                   "Deploy with the operator command under Revision and Image Digests in TroveInfrastructure/AWS.md.")
    if git("merge-base", "--is-ancestor", revision, deployed, check=False).returncode == 0:
        if skip_earlier:
            print(f"::notice title=Deployment skipped::The newer commit {deployed} is already deployed; "
                  f"{revision} is its ancestor and is not deployed.")
            return "skip", request
        raise Stop(EARLIER_COMMIT.format(revision=revision, deployed=deployed))
    reasons = []
    if changed_files(deployed, revision, SCHEMA_PATHS):
        reasons.append(SCHEMA_CHANGE.format(deployed=deployed, revision=revision, paths=", ".join(SCHEMA_PATHS)))
    cluster = (changed_files(deployed, revision, CLUSTER_ROOT_PATHS) +
               changed_files(deployed, revision, (CHART_VERSION_PATH,), "-G^ARGOCD_CHART_VERSION ="))
    if cluster:
        reasons.append(CLUSTER_ROOT_CHANGE.format(deployed=deployed, revision=revision, paths=", ".join(cluster)))
    if reasons:
        raise Stop(" ".join(reasons))
    print(f"Deploying {revision} over {deployed}.")
    return "deploy", request


def invoke(function: str, request: dict) -> dict:
    """Invoke the deployment function once and return its result."""
    with tempfile.TemporaryDirectory() as directory:
        payload, output = Path(directory) / "request.json", Path(directory) / "result.json"
        payload.write_text(json.dumps(request))
        # The function waits for the sync to start; a retried call would run it again.
        result = subprocess.run(
            ["aws", "lambda", "invoke", "--function-name", function, "--payload", f"fileb://{payload}",
             "--cli-read-timeout", "300", "--cli-connect-timeout", "30", "--output", "json", str(output)],
            capture_output=True, text=True, env={**os.environ, "AWS_MAX_ATTEMPTS": "1"})
        if result.returncode != 0:
            message = result.stderr.strip()
            if "ConcurrentInvocationLimitExceeded" in message or "TooManyRequests" in message:
                message += (" The spend limit may block the function; see Budget Controls in "
                            "TroveInfrastructure/AWS.md.")
            raise Stop(f"The deployment function could not be invoked: {message}")
        status = json.loads(result.stdout)
        answer = json.loads(output.read_text() or "null")
    if status.get("FunctionError"):
        message = answer.get("errorMessage") if isinstance(answer, dict) else answer
        unfinished = isinstance(answer, dict) and answer.get("errorType") == "Unfinished"
        raise (Unfinished if unfinished else Stop)(f"The deployment function refused or failed: {message}")
    if not isinstance(answer, dict) or answer.get("revision") != request["revision"]:
        raise Stop(f"The deployment function returned an unexpected result: {answer}")
    if request.get("confirmOnly"):
        print(f"The deployment function confirmed the images of {answer['revision']}.")
        return answer
    print(f"The deployment function set {answer['revision']} (previously {answer.get('previousRevision')}).")
    return answer


def confirm(function: str, request: dict, timeout: float, interval: float = 30) -> None:
    """Wait until the function confirms that the environment has completed the sync of these digests.

    The instance reports only its commit, which another candidate with other digests can share.
    """
    deadline = time.monotonic() + timeout
    while True:
        try:
            invoke(function, {**request, "confirmOnly": True})
            return
        except Unfinished:
            if time.monotonic() >= deadline:
                raise
        time.sleep(interval)


def verify(revision: str, base_url: str, timeout: float, interval: float = 15) -> None:
    """Wait until the instance serves the commit, then run the smoke check."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            served = served_revision(base_url)
        except (OSError, ValueError, Stop) as error:
            served = f"no answer ({error})"
        if served == revision:
            break
        if time.monotonic() >= deadline:
            raise Stop(f"The instance does not serve {revision} after {timeout:g} seconds; it reports {served}.")
        time.sleep(interval)
    print(f"The instance serves {revision}.")
    smoke_check(base_url)


def smoke_check(base_url: str) -> None:
    """The revision endpoint, the dashboard and the OpenID configuration of both realms answer 200."""
    for path in (REVISION_PATH, DASHBOARD_PATH, *OPENID_CONFIGURATION_PATHS):
        try:
            get(base_url + path)
        except (OSError, Stop) as error:
            raise Stop(f"Smoke check failed: {base_url + path}: {error}") from None
        print(f"Smoke check: {base_url + path} answered 200.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("plan", "verify"):
        command = commands.add_parser(name)
        command.add_argument("--revision", type=set_aws_revision.commit, required=True)
        command.add_argument("--hostname", required=True)
    commands.choices["plan"].add_argument("--candidate", required=True, help="candidate.json of the published candidate")
    commands.choices["plan"].add_argument("--request", required=True, help="where to write the function's request")
    commands.choices["plan"].add_argument("--output", required=True,
                                          help="file that receives action=deploy, action=verify or action=skip")
    commands.choices["plan"].add_argument("--skip-earlier", action="store_true",
                                          help="skip, instead of refusing, a commit that is an ancestor of the deployed one")
    commands.choices["verify"].add_argument("--timeout", type=float, default=1800)
    for name in ("invoke", "confirm"):
        command = commands.add_parser(name)
        command.add_argument("--function", required=True)
        command.add_argument("--request", required=True)
    commands.choices["confirm"].add_argument("--timeout", type=float, default=900)
    arguments = parser.parse_args()
    base_url = f"https://{arguments.hostname}" if "hostname" in arguments else None
    if base_url is not None and re.fullmatch(r"[a-z0-9.-]+", arguments.hostname) is None:
        parser.error("the hostname is a DNS name")
    try:
        if arguments.command == "plan":
            action, request = plan(arguments.candidate, arguments.revision, base_url,
                                   skip_earlier=arguments.skip_earlier)
            Path(arguments.request).write_text(json.dumps(request))
            with open(arguments.output, "a") as output:
                output.write(f"action={action}\n")
        elif arguments.command == "invoke":
            invoke(arguments.function, json.loads(Path(arguments.request).read_text()))
        elif arguments.command == "confirm":
            confirm(arguments.function, json.loads(Path(arguments.request).read_text()), arguments.timeout)
        else:
            verify(arguments.revision, base_url, arguments.timeout)
    except Stop as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
