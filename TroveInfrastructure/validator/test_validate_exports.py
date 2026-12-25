"""Tests for reading exported resources and judging the official findings."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest

import validate_exports as exports
import worker


ACCEPTED = {"issue": [{"severity": "information", "code": "informational", "diagnostics": "All OK"}]}


def resource(kind, identifier, **fields):
    return {"resourceType": kind, "id": identifier, "meta": {"profile": [exports.STUDY_PROFILES + "synthetic"]}, **fields}


def validate(raw):
    """Refuses a result without a version, as the study profile does."""
    outputs = json.loads(raw).get("output", [])
    if all("/_history/" in output["valueReference"]["reference"] for output in outputs):
        return ACCEPTED
    return {"issue": [{"severity": "error", "code": "invariant", "diagnostics": f"Constraint failed: {exports.VERSIONED_RESULT_RULE}"}]}


class ExportedResourceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.archive = Path(directory.name) / "export.tar"

    def write(self, statuses=tuple(sorted(exports.TASK_STATUSES)), changes=None):
        tasks = [resource("Task", status, status=status) for status in statuses]
        for task in tasks:
            if task["status"] == "completed":
                task["output"] = [{"valueReference": {"reference": "QuestionnaireResponse/one/_history/1"}}]
            task.update(changes or {})
        publication = {"resourceType": "Bundle", "entry": [
            {"resource": resource("ActivityDefinition", "activity")}, {"resource": resource("PlanDefinition", "plan")}
        ]}
        members = {
            "definitions/1/publication-1.json": json.dumps(publication),
            "definitions/2/questionnaire-1.json": json.dumps({"resourceType": "Questionnaire", "id": "questionnaire"}),
            "data/Task/part-1.ndjson": "".join(json.dumps(task) + "\n" for task in tasks),
            "manifest.json": "{}",
        }
        with tarfile.open(self.archive, "w") as tar:
            for name, text in members.items():
                member = tarfile.TarInfo(name)
                member.size = len(text.encode())
                tar.addfile(member, io.BytesIO(text.encode()))

    def test_every_definition_and_task_is_validated(self):
        self.write()
        counts, problems = exports.check(validate, [self.archive])
        self.assertEqual(problems, [])
        self.assertEqual(counts["resources"], {"ActivityDefinition": 1, "PlanDefinition": 1, "Task": 4})
        self.assertEqual(counts["taskStatuses"], dict.fromkeys(exports.TASK_STATUSES, 1))

    def test_missing_statuses_and_results_are_reported(self):
        self.write(statuses=("ready",))
        _, problems = exports.check(validate, [self.archive])
        self.assertEqual(problems, ["No cancelled Task was exported", "No completed Task was exported",
                                    "No failed Task was exported", "No Task with a result was exported"])

    def test_a_validator_that_accepts_the_altered_task_is_reported(self):
        self.write()
        _, problems = exports.check(lambda raw: ACCEPTED, [self.archive])
        self.assertEqual(problems, ["The validator accepted a Task whose result names no version"])

    def test_a_missing_profile_and_an_unevaluated_check_are_errors(self):
        self.write(changes={"meta": {}})
        _, problems = exports.check(validate, [self.archive])
        self.assertEqual(sum("study-profile" in problem for problem in problems), 4)
        rule = "Validation_VAL_Profile_Unknown"
        skipped = {"issue": [{"severity": "warning", "code": "informational", "diagnostics": "Not found",
                              "extension": [{"url": worker.MESSAGE_ID, "valueCode": rule}]}]}
        task = resource("Task", "one")
        self.assertEqual([item["rule"] for item in exports.findings(lambda raw: skipped, task, b"{}")], [rule])


if __name__ == "__main__":
    unittest.main()
