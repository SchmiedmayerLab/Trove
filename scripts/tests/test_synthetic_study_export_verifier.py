# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Verify accepted receipt lineage independently of otherwise self-consistent archive rows."""

import importlib.util
from pathlib import Path
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "TroveiOS/scripts/verify-synthetic-study-export.py"
SPEC = importlib.util.spec_from_file_location("synthetic_study_export_verifier", SCRIPT)
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)


def output(receipt_id, version):
    return {"valueReference": {"reference": f"QuestionnaireResponse/{receipt_id}/_history/{version}"}}


def measurement(code, unit, value):
    return {
        "code": {"coding": [{"system": "http://loinc.org", "code": code}]},
        "valueQuantity": {"system": "http://unitsofmeasure.org", "code": unit, "value": value},
    }


def observation(identifier, code, unit, value):
    return {"resourceType": "Observation", "id": identifier, **measurement(code, unit, value)}


class SyntheticStudyExportVerifierTests(unittest.TestCase):
    def setUp(self):
        self.accepted = [
            {"taskId": "german-task", "receiptId": "german-receipt", "version": 4},
            {"taskId": "english-task", "receiptId": "english-receipt", "version": 6},
            {"taskId": "home-vitals-task", "receiptId": "home-vitals-receipt", "version": 8},
        ]
        self.tasks = [
            {"id": row["taskId"], "output": [output(row["receiptId"], row["version"])]}
            for row in self.accepted
        ]
        self.responses = [
            {"id": row["receiptId"], "meta": {"versionId": str(row["version"])}}
            for row in self.accepted
        ]

    def test_exact_receipt_links_accept_any_archive_order(self):
        VERIFIER.check_task_links(self.tasks[::-1], self.responses, self.accepted)

    def test_original_inputs_without_accepted_completions(self):
        VERIFIER.check_task_links(self.tasks[:2], self.responses[:2], None)

    def test_home_vitals_requires_authoritative_completion_evidence(self):
        with self.assertRaisesRegex(ValueError, "Home Vitals verification requires accepted completions"):
            VERIFIER.check_study({}, home_vitals="https://example.test/home-vitals|1.0.0")

    def test_swapped_german_and_home_vitals_links_are_refused(self):
        self.tasks[0]["output"], self.tasks[2]["output"] = self.tasks[2]["output"], self.tasks[0]["output"]
        with self.assertRaisesRegex(ValueError, "accepted occurrence and receipt versions"):
            VERIFIER.check_task_links(self.tasks, self.responses, self.accepted)

    def test_two_links_on_one_task_and_none_on_another_are_refused(self):
        self.tasks[0]["output"].extend(self.tasks[2].pop("output"))
        with self.assertRaisesRegex(ValueError, "exactly one response link"):
            VERIFIER.check_task_links(self.tasks, self.responses, self.accepted)

    def test_matching_but_incorrect_versions_are_refused(self):
        self.tasks[2]["output"] = [output("home-vitals-receipt", 9)]
        self.responses[2]["meta"]["versionId"] = "9"
        with self.assertRaisesRegex(ValueError, "accepted occurrence and receipt versions"):
            VERIFIER.check_task_links(self.tasks, self.responses, self.accepted)


class HomeVitalsObservationTests(unittest.TestCase):
    def setUp(self):
        subject = {"type": "Patient", "identifier": {"system": "urn:trove:study:synthetic:participants", "value": "participant"}}
        self.response = {"id": "receipt", "meta": {"versionId": "8"}, "subject": subject}
        self.accepted = [
            {"taskId": "bilingual", "receiptId": "english-receipt", "version": 4},
            {"taskId": "home-vitals", "receiptId": "receipt", "version": 8, "homeVitals": True,
             "subjectSystem": subject["identifier"]["system"], "subjectId": subject["identifier"]["value"]},
        ]
        link = {"type": "QuestionnaireResponse", "reference": "QuestionnaireResponse/receipt/_history/8"}
        self.native_and_withings = [
            observation("native-1", "8867-4", "/min", 73),
            observation("native-2", "8867-4", "/min", 73),
            observation("withings-1", "29463-7", "kg", 72.5),
        ]
        self.weight = dict(observation("task-weight", "29463-7", "kg", 72.5), subject=subject, derivedFrom=[dict(link)])
        self.pressure = {
            "id": "task-pressure", "resourceType": "Observation", "subject": subject, "derivedFrom": [dict(link)],
            "code": {"coding": [{"system": "http://loinc.org", "code": "85354-9"}]},
            "component": [measurement("8480-6", "mm[Hg]", 118), measurement("8462-4", "mm[Hg]", 76)],
        }

    def verify(self):
        VERIFIER.check_home_vitals_receipt(self.response, self.accepted)
        VERIFIER.check_observations([self.pressure, *self.native_and_withings, self.weight], self.response)

    def test_both_weights_and_pressure_panel_resolve_through_exact_home_vitals_version(self):
        self.verify()

    def test_native_and_withings_only_still_pass_when_home_vitals_is_absent(self):
        VERIFIER.check_observations(self.native_and_withings)

    def test_receipt_only_study_checks_exact_home_vitals_without_derived_measurements(self):
        canonical = "https://site.trove.test/fhir/Questionnaire/home-vitals|1.0.0"
        home = dict(self.response, resourceType="QuestionnaireResponse", questionnaire=canonical, language="en-US", item=[
            {"linkId": "body-weight", "answer": [{"valueQuantity": measurement("29463-7", "kg", 72.5)["valueQuantity"]}]},
            {"linkId": "blood-pressure", "item": [
                {"linkId": name, "answer": [{"valueQuantity": measurement(code, "mm[Hg]", value)["valueQuantity"]}]}
                for name, code, value in [("systolic", "8480-6", 118), ("diastolic", "8462-4", 76)]
            ]},
        ])
        accepted = [*self.accepted, {"taskId": "german", "receiptId": "german-receipt", "version": 7}]
        responses = [home] + [
            {"id": receipt, "meta": {"versionId": version}, "resourceType": "QuestionnaireResponse",
             "questionnaire": "bilingual", "language": language, "item": [
                 {"linkId": "visited", "answer": [{"valueBoolean": True}]},
                 {"linkId": "drink", "answer": [{"valueCoding": {"code": "coffee"}}]},
             ]}
            for receipt, version, language in [("english-receipt", "4", "en-US"), ("german-receipt", "7", "de")]
        ]
        records = {
            "Task": [{"id": item["taskId"], "status": "completed", "output": [output(item["receiptId"], item["version"])]}
                     for item in accepted],
            "QuestionnaireResponse": responses, "Observation": self.native_and_withings,
        }
        VERIFIER.check_study(records, canonical, accepted, home_vitals_receipt_only=True)
        with self.assertRaisesRegex(ValueError, "observations are missing"):
            VERIFIER.check_study(records, canonical, accepted)
        home["subject"] = None
        with self.assertRaisesRegex(ValueError, "does not identify its accepted participant"):
            VERIFIER.check_study(records, canonical, accepted, home_vitals_receipt_only=True)
        home["subject"] = self.response["subject"]
        records["Observation"] = [*self.native_and_withings, self.weight, self.pressure]
        VERIFIER.check_study(records, canonical, accepted)
        with self.assertRaisesRegex(ValueError, "lineage does not match"):
            VERIFIER.check_study(records, canonical, accepted, home_vitals_receipt_only=True)

    def test_wrong_response_version_is_refused(self):
        self.pressure["derivedFrom"][0]["reference"] = "QuestionnaireResponse/receipt/_history/9"
        with self.assertRaisesRegex(ValueError, "exact Home Vitals response version"):
            self.verify()

    def test_wrong_enrollment_is_refused(self):
        self.weight["subject"] = {"type": "Patient"}
        with self.assertRaisesRegex(ValueError, "subjects differ"):
            self.verify()

    def test_reassigned_response_and_observation_links_cannot_replace_the_expected_home_vitals_receipt(self):
        self.response.update(id="english-receipt", meta={"versionId": "4"})
        for derived in (self.weight, self.pressure):
            derived["derivedFrom"][0]["reference"] = "QuestionnaireResponse/english-receipt/_history/4"
        with self.assertRaisesRegex(ValueError, "differs from its accepted receipt version"):
            self.verify()

    def test_matching_but_null_subjects_are_refused(self):
        self.response["subject"] = self.weight["subject"] = self.pressure["subject"] = None
        with self.assertRaisesRegex(ValueError, "does not identify its accepted participant"):
            self.verify()

    def test_partial_blood_pressure_panel_is_refused(self):
        self.pressure["component"].pop()
        with self.assertRaisesRegex(ValueError, "both exact component quantities"):
            self.verify()

    def test_withings_weight_does_not_substitute_for_missing_task_weight(self):
        self.weight.pop("derivedFrom")
        with self.assertRaisesRegex(ValueError, "Unexpected observation code, origin or count"):
            self.verify()

    def test_matching_units_without_ucum_are_refused(self):
        self.weight["valueQuantity"]["system"] = "https://site.trove.test/units"
        with self.assertRaisesRegex(ValueError, "coded UCUM"):
            self.verify()

    def source_records(self):
        observations = [*self.native_and_withings, self.weight, self.pressure]
        membership = [
            {"resource": f"Observation/{row['id']}", "version": f"version-{index}"}
            for index, row in enumerate(observations)
        ]
        expected = {"healthkit": ["version-0", "version-1"], "withings": ["version-2"]}
        return {"Observation": observations, "ClinicalMembership": membership}, expected

    def test_archive_membership_matches_independent_source_versions(self):
        records, expected = self.source_records()
        VERIFIER.check_source_versions(records, expected)

    def test_weight_rows_cannot_swap_their_intake_versions(self):
        records, expected = self.source_records()
        withings, home = records["ClinicalMembership"][2:4]
        withings["version"], home["version"] = home["version"], withings["version"]
        with self.assertRaisesRegex(ValueError, "differs from the authorized intake versions"):
            VERIFIER.check_source_versions(records, expected)


if __name__ == "__main__":
    unittest.main()
