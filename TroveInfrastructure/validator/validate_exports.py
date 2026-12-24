"""Validate the study definitions and Tasks of frozen exports with the official validator.

The server's export tests write their archives to TROVE_EXPORT_EVIDENCE_DIRECTORY. This command reads every
PlanDefinition, ActivityDefinition and Task from them and validates it against the pinned packages. A Task is
validated with its exported bytes; a definition is a member of a publication Bundle and is serialized again. Run it in the validator image without a network.
"""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
from collections import Counter
import json
from pathlib import Path
import signal
import tarfile

import worker


STUDY_PROFILES = "https://grovealliance.org/fhir/study/StructureDefinition/"
TYPES = ("ActivityDefinition", "PlanDefinition", "Task")
TASK_STATUSES = {"ready", "completed", "failed", "cancelled"}
VERSIONED_RESULT_RULE = "grove-study-questionnaire-task-result-1"


def resources(archive):
    """Yields each exported Task with its bytes, and each definition of a publication Bundle serialized again."""
    with tarfile.open(archive) as tar:
        for member in tar:
            if not member.isfile() or not member.name.startswith(("definitions/", "data/Task/")):
                continue
            content = tar.extractfile(member).read()
            for raw in content.splitlines() if member.name.endswith(".ndjson") else [content]:
                resource = json.loads(raw)
                if resource["resourceType"] == "Bundle":
                    for entry in resource["entry"]:
                        yield entry["resource"], json.dumps(entry["resource"], ensure_ascii=False).encode()
                else:
                    yield resource, raw


def findings(validate, resource, raw):
    """The errors of one resource, including a check that did not run."""
    diagnostics = [worker.issue_diagnostic(issue, {}) for issue in validate(raw)["issue"]]
    errors = [item for item in diagnostics if item["severity"] == "error" or item["rule"] in worker.NOT_EVALUATED]
    if not any(profile.startswith(STUDY_PROFILES) for profile in resource.get("meta", {}).get("profile", [])):
        errors.append(worker.diagnostic("error", "trove", "study-profile", resource["resourceType"], "The study profile is not claimed."))
    return errors


def unversioned_result(task):
    """The same Task with a result reference that names no version."""
    changed = json.loads(json.dumps(task))
    reference = changed["output"][0]["valueReference"]
    reference["reference"] = reference["reference"].split("/_history/")[0]
    return changed


def check(validate, archives):
    """Validates all archives and one altered Task that must be refused. Returns the counts and the problems."""
    counts, statuses, problems, completed = Counter(), Counter(), [], None
    for archive in archives:
        for resource, raw in resources(archive):
            kind = resource["resourceType"]
            if kind not in TYPES:
                continue
            counts[kind] += 1
            if kind == "Task":
                statuses[resource["status"]] += 1
                completed = completed or (resource if resource.get("output") else None)
            problems += [f"{archive.name} {kind}/{resource['id']}: {item['rule']} at {item['path']}: {item['message']}"
                         for item in findings(validate, resource, raw)]
    problems += [f"No {kind} was exported" for kind in TYPES if not counts[kind]]
    problems += [f"No {status} Task was exported" for status in sorted(TASK_STATUSES - statuses.keys())]
    if completed is None:
        problems.append("No Task with a result was exported")
    else:
        altered = unversioned_result(completed)
        refused = findings(validate, altered, json.dumps(altered, ensure_ascii=False).encode())
        if not any(VERSIONED_RESULT_RULE in item["message"] for item in refused):
            problems.append("The validator accepted a Task whose result names no version")
    return {"resources": dict(counts), "taskStatuses": dict(statuses)}, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exports", type=Path, help="Directory with the exported .tar archives")
    parser.add_argument("--assets", type=Path, default=worker.ASSETS, help="Prepared validator assets")
    arguments = parser.parse_args()
    archives = sorted(arguments.exports.glob("*.tar"))
    if not archives:
        parser.error("The directory holds no exported archive")
    signal.signal(signal.SIGALRM, worker.Handler.read_timeout)
    validator = worker.Validator(arguments.assets)
    try:
        counts, problems = check(validator.engine.validate, archives)
    finally:
        validator.close()
    print(json.dumps({"validatorIdentity": validator.identity, "archives": [path.name for path in archives], **counts}, indent=2))
    for problem in problems:
        print(problem)
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
