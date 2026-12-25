"""Checks against the real pinned validator.

The checks run only when TROVE_TEST_VALIDATOR_ASSETS names prepared validator assets.
Run them with outbound network denied, for example in a container without a network. That isolation is what the
checks rely on. The network probe in setUpClass only stops a run that was started online by accident.
"""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import json
import os
from pathlib import Path
import signal
import socket
import sys
import unittest

import worker


ASSETS = os.environ.get("TROVE_TEST_VALIDATOR_ASSETS")
# Canonicals of implementation guides outside the pinned package set.
EXTERNAL_PROFILE = "http://hl7.org/fhir/us/davinci-dtr/StructureDefinition/dtr-std-questionnaire"
EXTERNAL_RESPONSE_PROFILE = "http://hl7.org/fhir/us/davinci-dtr/StructureDefinition/dtr-questionnaireresponse"
EXTERNAL_EXTENSION = "http://hl7.org/fhir/us/core/StructureDefinition/us-core-race"
EXTERNAL_VALUE_SET = "http://hl7.org/fhir/us/core/ValueSet/omb-race-category"
RACE = {"system": "urn:oid:2.16.840.1.113883.6.238", "code": "1002-5"}


def questionnaire():
    return {
        "resourceType": "Questionnaire",
        "meta": {"profile": [worker.QUESTIONNAIRE_PROFILE]},
        "language": "en-US",
        "extension": [{"url": "http://hl7.org/fhir/StructureDefinition/artifact-versionAlgorithm",
                       "valueCoding": {"system": "http://hl7.org/fhir/version-algorithm", "code": "semver"}}],
        "url": "https://questionnaires.trove.test/fhir/Questionnaire/offline-packages",
        "version": "1.0.0",
        "name": "OfflinePackages",
        "title": "Offline package check",
        "status": "active",
        "subjectType": ["Patient"],
        "item": [
            {"linkId": "visited", "text": "Did you visit a cafe this week?", "type": "boolean", "required": True},
            {"linkId": "race", "text": "Race", "type": "choice", "answerOption": [{"valueCoding": RACE}]},
        ],
    }


def response():
    return {
        "resourceType": "QuestionnaireResponse",
        "meta": {"profile": [worker.RESPONSE_PROFILE]},
        "language": "en-US",
        "extension": [{"url": "http://hl7.org/fhir/StructureDefinition/questionnaireresponse-completionMode",
                       "valueCodeableConcept": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/v3-ParticipationMode",
                                                            "code": "ELECTRONIC"}]}}],
        "identifier": {"system": "https://responses.trove.test/id", "value": "synthetic-1"},
        "questionnaire": "https://questionnaires.trove.test/fhir/Questionnaire/offline-packages|1.0.0",
        "status": "completed",
        "subject": {"reference": "Patient/synthetic"},
        "authored": "2026-08-19T12:00:00-07:00",
        "item": [{"linkId": "visited", "answer": [{"valueBoolean": True}]}, {"linkId": "race", "answer": [{"valueCoding": RACE}]}],
    }


# Two options of every type that a choice question can offer.
OPTIONS = {
    "valueCoding": (RACE, {**RACE, "code": "2028-9"}),
    "valueString": ("Coffee", "Tea"),
    "valueInteger": (1, 2),
    "valueDate": ("2026-01-01", "2026-01-02"),
    "valueTime": ("12:00:00", "13:00:00"),
}


def choices():
    """Questions with every option type, and an answer with the first option, with the second one and with the participant's own text.

    The first option enables a required follow-up. The own text comes without a condition on its question: the official
    validator stops without a result when a condition and the answer have different types.
    """
    items, answers = [], []
    for kind, selected in (("choice", 0), ("open-choice", 1), ("open-choice", None)):
        for key, options in OPTIONS.items():
            link = f"{kind}-{selected}-{key}"
            items.append({"linkId": link, "text": "Selection", "type": kind, "answerOption": [{key: option} for option in options]})
            if selected is None:
                answers.append({"linkId": link, "answer": [{"valueString": "Other"}]})
                continue
            items.append({"linkId": f"{link}-reason", "text": "Reason", "type": "string", "required": True, "enableWhen": [
                {"question": link, "operator": "=", key.replace("value", "answer"): options[0]}]})
            answers.append({"linkId": link, "answer": [{key: options[selected]}]})
            if selected == 0:
                answers.append({"linkId": f"{link}-reason", "answer": [{"valueString": "Synthetic"}]})
    return {**questionnaire(), "item": items}, {**response(), "item": answers}


def pair(questionnaire, response):
    return "".join((worker.PAIR_PREFIX, json.dumps(questionnaire), worker.PAIR_INFIX, json.dumps(response),
                    worker.PAIR_SUFFIX)).encode()


@unittest.skipUnless(ASSETS, "requires TROVE_TEST_VALIDATOR_ASSETS")
class ExternalPackageTests(unittest.TestCase):
    """A resource that needs a package outside the pinned set is never counted as valid."""

    @classmethod
    def setUpClass(cls):
        try:
            socket.create_connection(("packages.fhir.org", 443), timeout=5).close()
        except OSError:
            pass
        else:
            raise RuntimeError("Outbound network is available; run these checks with the network denied.")
        # The validator adds its Grove scripts to sys.path; the worker's deadline needs its SIGALRM handler.
        cls.path = list(sys.path)
        cls.alarm = signal.signal(signal.SIGALRM, worker.Handler.read_timeout)
        try:
            cls.validator = worker.Validator(Path(ASSETS))
        except BaseException:
            cls.restore()
            raise

    @classmethod
    def tearDownClass(cls):
        try:
            cls.validator.close()
        finally:
            cls.restore()

    @classmethod
    def restore(cls):
        signal.signal(signal.SIGALRM, cls.alarm)
        sys.path[:] = cls.path

    def validate(self, route, raw):
        replies = []
        self.validator.respond(route, raw, lambda *reply: replies.append(reply))
        status, result = replies[0]
        self.assertEqual(result["validatorIdentity"], self.validator.identity)
        return status, result

    def assert_not_evaluated(self, result, rule):
        self.assertEqual(result["status"], "incomplete", result["diagnostics"][:5])
        self.assertIn(rule, worker.NOT_EVALUATED)
        self.assertIn(rule, [item["rule"] for item in result["diagnostics"]])

    def test_pinned_resources_are_valid(self):
        status, result = self.validate(worker.ROUTES[1], json.dumps(questionnaire()).encode())
        self.assertEqual((status, result["status"]), (200, "valid"), result["diagnostics"][:5])
        status, result = self.validate(worker.ROUTES[2], pair(questionnaire(), response()))
        self.assertEqual((status, result["status"]), (200, "valid"), result["diagnostics"][:5])
        status, result = self.validate(worker.ROUTES[3], json.dumps(response()).encode())
        self.assertEqual((status, result["valid"]), (200, True), result)

    def test_answers_of_every_option_type_are_valid(self):
        definition, answers = choices()
        status, result = self.validate(worker.ROUTES[1], json.dumps(definition).encode())
        self.assertEqual((status, result["status"]), (200, "valid"), result["diagnostics"][:5])
        status, result = self.validate(worker.ROUTES[3], json.dumps(answers).encode())
        self.assertEqual((status, result["valid"]), (200, True), result)
        status, result = self.validate(worker.ROUTES[2], pair(definition, answers))
        self.assertEqual((status, result["status"]), (200, "valid"), result["diagnostics"][:5])

    def test_external_questionnaire_profile_is_incomplete(self):
        resource = questionnaire()
        resource["meta"]["profile"].append(EXTERNAL_PROFILE)
        status, result = self.validate(worker.ROUTES[1], json.dumps(resource).encode())
        self.assertEqual(status, 422)
        self.assert_not_evaluated(result, "VALIDATION_VAL_PROFILE_UNKNOWN_ERROR")

    def test_pair_refuses_example_identifier_system_under_worker_url_policy(self):
        resource = response()
        resource["identifier"]["system"] = "https://study.example.org/fhir/NamingSystem/task-response"
        status, result = self.validate(worker.ROUTES[2], pair(questionnaire(), resource))
        self.assertEqual((status, result["status"]), (422, "invalid"))
        self.assertTrue(any(item["severity"] == "error" and item["path"].startswith("QuestionnaireResponse.identifier")
                            for item in result["diagnostics"]), result["diagnostics"])

    def test_external_extension_is_invalid(self):
        resource = questionnaire()
        resource["item"][0]["extension"] = [{"url": EXTERNAL_EXTENSION, "valueString": "synthetic"}]
        status, result = self.validate(worker.ROUTES[1], json.dumps(resource).encode())
        self.assertEqual((status, result["status"]), (422, "invalid"))
        self.assertIn("Extension_EXT_Unknown_NotHere", [item["rule"] for item in result["diagnostics"] if item["severity"] == "error"])

    def test_answer_from_external_value_set_is_incomplete(self):
        resource = questionnaire()
        del resource["item"][1]["answerOption"]
        resource["item"][1]["answerValueSet"] = EXTERNAL_VALUE_SET
        status, result = self.validate(worker.ROUTES[2], pair(resource, response()))
        self.assertEqual(status, 422)
        self.assert_not_evaluated(result, "Terminology_TX_ValueSet_NotFound")

    def test_external_response_profile_is_incomplete(self):
        resource = response()
        resource["meta"]["profile"].append(EXTERNAL_RESPONSE_PROFILE)
        status, result = self.validate(worker.ROUTES[2], pair(questionnaire(), resource))
        self.assertEqual(status, 422)
        self.assert_not_evaluated(result, "VALIDATION_VAL_PROFILE_UNKNOWN_ERROR")
        # The admission route has no incomplete status; a check it could not run makes it unavailable, never valid.
        status, result = self.validate(worker.ROUTES[3], json.dumps(resource).encode())
        self.assertEqual((status, result["valid"], result.get("code")), (503, False, "validator_unavailable"))


if __name__ == "__main__":
    unittest.main()
