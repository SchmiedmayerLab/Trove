# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Prepare an explicit first-use Job from a verified suspended publisher snapshot."""

import argparse
import copy
import json
import re
import sys
from pathlib import Path

from certificate_publisher_identity import JOB_DEADLINE
from set_aws_revision import CANDIDATE, candidate, digest


def publisher_pod(spec: dict) -> bool:
    return spec.get("serviceAccountName") == "trove-certificate-publisher" or any(
        container.get("name") == "publish-certificate" or
        "publish-certificate" in container.get("command", []) + container.get("args", [])
        for container in spec.get("containers", [])
    )


def require_no_publisher_attempts(jobs: dict, pods: dict) -> None:
    for inventory, api, kind in ((jobs, "batch/v1", "JobList"), (pods, "v1", "PodList")):
        if (inventory.get("apiVersion") != api or inventory.get("kind") != kind or
                not isinstance(inventory.get("items"), list) or inventory.get("metadata", {}).get("continue")):
            raise ValueError("A complete namespace inventory of Jobs and Pods is required.")
    if any(publisher_pod(job["spec"]["template"]["spec"]) or any(
        ref.get("kind") == "CronJob" and ref.get("name") == "trove-certificate-publisher"
        for ref in job["metadata"].get("ownerReferences", [])
    ) for job in jobs["items"]) or any(publisher_pod(pod["spec"]) for pod in pods["items"]):
        raise ValueError("Reconcile all existing certificate publication attempts before first use.")


def first_use_job(cronjob: dict, server_digest: str, generation: str, name: str, *,
                  environment: str, hostname: str, arn: str, region: str, jobs: dict, pods: dict,
                  service_account: dict, publisher_role_arn: str) -> dict:
    """Return a new manifest for operator review, leaving the scheduled template intact."""
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", name):
        raise ValueError("Expected a DNS-label Job name of at most 63 characters.")
    if generation.lower() == "disabled" or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", generation):
        raise ValueError("Expected the registered active generation.")
    expected_image = f"{CANDIDATE['server'][1]}@{digest(server_digest)}"
    metadata = cronjob.get("metadata", {})
    if (cronjob.get("apiVersion") != "batch/v1" or cronjob.get("kind") != "CronJob" or
            metadata.get("namespace") != "trove" or metadata.get("name") != "trove-certificate-publisher" or
            cronjob.get("spec", {}).get("suspend") is not True or cronjob.get("status", {}).get("active")):
        raise ValueError("Expected the suspended trove certificate publisher CronJob.")
    require_no_publisher_attempts(jobs, pods)
    if (not re.fullmatch(r"[a-z][a-z0-9]{1,15}", environment) or environment == "tlsrehearsal"
            or not re.fullmatch(r"[a-z0-9-]+", region) or not re.fullmatch(
                rf"arn:aws:secretsmanager:{re.escape(region)}:[0-9]{{12}}:secret:tls-certificate-[A-Za-z0-9]{{6}}", arn)):
        raise ValueError("Expected the exact trusted environment and certificate store ARN.")
    account = arn.split(":")[4]
    service_metadata = service_account.get("metadata", {})
    if (not re.fullmatch(
            rf"arn:aws:iam::{re.escape(account)}:role/trove-{re.escape(environment)}-certpub-[0-9a-f]{{32}}", publisher_role_arn)
            or service_account.get("apiVersion") != "v1" or service_account.get("kind") != "ServiceAccount"
            or service_metadata.get("namespace") != "trove" or service_metadata.get("name") != "trove-certificate-publisher"
            or service_metadata.get("deletionTimestamp")
            or service_metadata.get("annotations", {}).get("eks.amazonaws.com/role-arn") != publisher_role_arn):
        raise ValueError("The live service account must match the independently verified generation-specific publisher role.")
    spec = copy.deepcopy(cronjob["spec"]["jobTemplate"]["spec"])
    limits = (spec.get("parallelism", 1), spec.get("completions", 1), spec.get("backoffLimit"))
    if (any(type(value) is not int for value in limits) or limits != (1, 1, 0) or
            spec.get("completionMode", "NonIndexed") != "NonIndexed" or
            any(spec.get(key) is not None for key in ("backoffLimitPerIndex", "maxFailedIndexes", "podFailurePolicy", "successPolicy"))):
        raise ValueError("The first-use Job must permit exactly one completion without retries.")
    if spec.get("activeDeadlineSeconds") != JOB_DEADLINE:
        raise ValueError(f"The first-use Job must end after {JOB_DEADLINE} seconds.")
    pod = spec["template"]["spec"]
    if "activeDeadlineSeconds" in pod:
        raise ValueError(f"The publisher Pod must have no deadline of its own, so only the Job's {JOB_DEADLINE} seconds end it.")
    containers = pod.get("containers", [])
    if (pod.get("serviceAccountName") != "trove-certificate-publisher" or pod.get("restartPolicy") != "Never" or
            pod.get("initContainers") or len(containers) != 1 or
            containers[0].get("name") != "publish-certificate" or containers[0].get("image") != expected_image or
            containers[0].get("imagePullPolicy") != "Always" or containers[0].get("envFrom") or
            containers[0].get("restartPolicy") is not None or containers[0].get("restartPolicyRules") is not None or
            containers[0].get("command") != ["./TroveServer", "publish-certificate"] or containers[0].get("args") not in (None, [])):
        raise ValueError("The scheduled template does not match the verified publisher command and image.")
    container = containers[0]
    expected_env = {"TROVE_ENVIRONMENT": environment, "TROVE_TLS_HOSTNAME": hostname, "TROVE_TLS_SECRET_ARN": arn,
                    "TROVE_TLS_ACTIVE_GENERATION": generation, "AWS_REGION": region}
    env = container.get("env", [])
    if (len(env) != len(expected_env) or {entry["name"]: entry.get("value") for entry in env} != expected_env or
            any(set(entry) != {"name", "value"} for entry in env)):
        raise ValueError("The publisher template does not match the registered environment and generation.")
    container["args"] = ["--first-use"]
    return {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": name, "namespace": "trove"}, "spec": spec}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cronjob", type=Path, required=True, help="Verified live CronJob snapshot as JSON.")
    parser.add_argument("--jobs", type=Path, required=True, help="Complete live JobList in the trove namespace.")
    parser.add_argument("--pods", type=Path, required=True, help="Complete live PodList in the trove namespace.")
    parser.add_argument("--service-account", type=Path, required=True, help="Verified live publisher ServiceAccount snapshot as JSON.")
    parser.add_argument("--publisher-role-arn", required=True, help="Independently verified generation-specific role ARN.")
    parser.add_argument("--candidate", type=Path, required=True, help="Verified publication candidate.json.")
    parser.add_argument("--generation", required=True)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--arn", required=True, help="Independently verified certificate store ARN.")
    parser.add_argument("--region", required=True)
    parser.add_argument("--name", required=True)
    args = parser.parse_args()
    try:
        revision, digests, _ = candidate(str(args.candidate))
        if revision == "0" * 40:
            raise ValueError("Expected a nonzero immutable revision.")
        job = first_use_job(json.loads(args.cronjob.read_text()), digests["server"], args.generation, args.name,
                            environment=args.environment, hostname=args.hostname, arn=args.arn, region=args.region,
                            jobs=json.loads(args.jobs.read_text()), pods=json.loads(args.pods.read_text()),
                            service_account=json.loads(args.service_account.read_text()), publisher_role_arn=args.publisher_role_arn)
    except (argparse.ArgumentTypeError, IndexError, KeyError, OSError, TypeError, ValueError):
        sys.exit("Refused: Could not prepare first-use Job from the verified suspended publisher and candidate.")
    print(json.dumps(job, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
