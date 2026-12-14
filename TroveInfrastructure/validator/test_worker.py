"""Serialization and fail-closed boundary regressions; real validator smoke is separate."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import hashlib
import json
import io
from contextlib import redirect_stderr
from email.message import Message
import tempfile
import socketserver
import subprocess
from types import SimpleNamespace
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import worker


MESSAGE_ID = "http://hl7.org/fhir/StructureDefinition/operationoutcome-message-id"


def official_issue(severity, message_id, expression, text="synthetic finding"):
    return {"severity": severity, "code": "processing", "details": {"text": text}, "expression": [expression],
            "extension": [{"url": MESSAGE_ID, "valueString": message_id}]}


def outcome(*issues):
    return {"resourceType": "OperationOutcome", "issue": list(issues) or [official_issue("information", "All_OK", "Questionnaire")]}


def private_text_issues(root):
    secret = "SyntheticLicensedOnlyDisplay"
    path = root + ".item[0]"
    structural = official_issue("error", "Inv_Failed", path, secret)
    terminology = official_issue("warning", "Terminology_TX_NoValid_15", path, secret)
    terminology["details"]["coding"] = [{"system": worker.TX_ISSUE_TYPE, "code": "invalid-display", "display": secret}]
    terminology["diagnostics"] = secret
    unknown = official_issue("information", secret, root + "." + secret, secret)
    return secret, (structural, terminology, unknown)


class QuestionnaireValidationTests(unittest.TestCase):
    def setUp(self):
        self.validator = object.__new__(worker.Validator)
        self.validator.manifest = {"contractRevision": "pinned"}
        self.validator.identity = "sha256:pinned"
        self.validator.questionnaire_rules = Mock(return_value=[])
        self.validator.engine = Mock()
        self.validator.engine.validate.return_value = outcome()
        self.resource = {
            "resourceType": "Questionnaire",
            "meta": {"profile": [worker.QUESTIONNAIRE_PROFILE]},
            "language": "en-US",
            "item": [{"linkId": "a", "text": "Question", "_text": {"extension": [
                {"url": worker.TRANSLATION, "extension": [{"url": "lang", "valueCode": "de"}, {"url": "content", "valueString": "Frage"}]}
            ]}}],
        }

    def validate(self):
        raw = json.dumps(self.resource).encode()
        status, response = self.validator.validate_questionnaire(raw)
        self.assertEqual(response["purpose"], "questionnaire")
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual((response["contractRevision"], response["validatorIdentity"]), ("pinned", "sha256:pinned"))
        return status, response

    def test_runs_both_validation_layers_and_binds_original_bytes(self):
        status, response = self.validate()
        self.assertEqual((status, response["status"]), (200, "valid"))
        self.validator.questionnaire_rules.assert_called_once_with(self.resource)
        self.validator.engine.validate.assert_called_once_with(json.dumps(self.resource).encode())
        self.assertEqual(response["diagnostics"][0]["rule"], "All_OK")

    def test_missing_profile_does_not_contact_engine(self):
        for profiles in ([], ["https://example.org/StructureDefinition/other"]):
            with self.subTest(profiles=profiles):
                self.resource["meta"]["profile"] = profiles
                status, response = self.validate()
                self.assertEqual((status, response["status"]), (422, "invalid"))
                self.assertEqual(response["diagnostics"][0]["rule"], "profile-required")
                self.validator.engine.validate.assert_not_called()

    def test_reports_companion_and_official_findings_with_rule_path_and_language(self):
        self.validator.questionnaire_rules.return_value = [
            SimpleNamespace(rule="qg-version-1", path="Questionnaire.version", message="Version is not valid", severity="error")]
        self.validator.engine.validate.return_value = outcome(
            official_issue("warning", "Synthetic_Warning", "Questionnaire.item[0]"),
            official_issue("error", "Inv_Failed", "Questionnaire.item[0].text.extension[0]", "Constraint failed: qg-translation-1"))
        status, response = self.validate()
        self.assertEqual((status, response["status"]), (422, "invalid"))
        self.assertEqual([(item["severity"], item["source"], item["rule"], item["path"], item.get("language")) for item in response["diagnostics"]], [
            ("error", "grove", "qg-version-1", "Questionnaire.version", None),
            ("error", "fhir", "Inv_Failed", "Questionnaire.item[0].text.extension[0]", "de"),
            ("warning", "fhir", "Synthetic_Warning", "Questionnaire.item[0]", None),
        ])

    def test_skipped_official_check_is_incomplete_not_valid(self):
        for message_id in worker.NOT_EVALUATED:
            with self.subTest(message_id=message_id):
                self.validator.engine.validate.return_value = outcome(official_issue("warning", message_id, "Questionnaire"))
                status, response = self.validate()
                self.assertEqual((status, response["status"]), (422, "incomplete"))

    def test_engine_failure_is_unavailable_unless_rules_already_failed(self):
        self.validator.engine.validate.side_effect = TimeoutError("private diagnostic")
        status, response = self.validate()
        self.assertEqual((status, response["status"], response["diagnostics"]), (503, "unavailable", []))
        self.assertNotIn("private diagnostic", json.dumps(response))
        self.validator.questionnaire_rules.return_value = [
            SimpleNamespace(rule="qg-version-1", path="Questionnaire.version", message="Version is not valid", severity="error")]
        status, response = self.validate()
        self.assertEqual((status, response["status"]), (422, "invalid"))

    def test_unknown_companion_severity_counts_as_an_error(self):
        self.validator.questionnaire_rules.return_value = [
            SimpleNamespace(rule="qg-synthetic", path="Questionnaire", message="Synthetic", severity="fatal")]
        status, response = self.validate()
        self.assertEqual((status, response["status"], response["diagnostics"][0]["severity"]), (422, "invalid", "error"))

    def test_every_route_validates_and_delivers_inside_the_lock(self):
        validator = object.__new__(worker.Validator)
        events = []
        for method in ("validate", "validate_questionnaire", "validate_questionnaire_response",
                       "validate_response_structure", "validate_task_observation_exchange"):
            setattr(validator, method, Mock(side_effect=lambda raw: events.append(("validate", worker.VALIDATION_LOCK.locked())) or (200, {})))

        def deliver(*_reply):
            events.append(("deliver", worker.VALIDATION_LOCK.locked()))
        for route in worker.ROUTES:
            events.clear()
            validator.respond(route, b"{}", deliver)
            self.assertEqual(events, [("validate", True), ("deliver", True)])
            self.assertFalse(worker.VALIDATION_LOCK.locked())

    def test_failed_delivery_releases_the_lock_without_starting_the_engine(self):
        validator = object.__new__(worker.Validator)
        validator.engine = Mock(ready=False, idle_after_pair=False)
        validator.validate = Mock(return_value=(200, {}))
        with self.assertRaises(BrokenPipeError):
            validator.respond(worker.ROUTES[0], b"{}", Mock(side_effect=BrokenPipeError()))
        self.assertFalse(worker.VALIDATION_LOCK.locked())
        validator.engine.start.assert_not_called()

    def test_companion_failure_to_read_is_invalid(self):
        self.validator.questionnaire_rules.side_effect = TypeError("private")
        status, response = self.validate()
        self.assertEqual((status, response["status"], response["diagnostics"][0]["rule"]), (422, "invalid", "questionnaire-rules"))

    def test_invalid_json_never_reaches_rules_or_engine(self):
        status, response = self.validator.validate_questionnaire(b'{"x":1,"x":2}')
        self.assertEqual((status, response["status"], response["purpose"]), (422, "invalid", "questionnaire"))
        self.assertEqual(response["diagnostics"][0]["rule"], "invalid-json")
        self.validator.questionnaire_rules.assert_not_called()
        self.validator.engine.validate.assert_not_called()

    def test_diagnostics_are_bounded_in_count_and_size(self):
        self.validator.engine.validate.return_value = outcome(*[
            official_issue("error", "Synthetic", f"Questionnaire.item[{index}]", "é" * 5000) for index in range(500)])
        status, response = self.validate()
        self.assertEqual(response["status"], "invalid")
        self.assertLessEqual(len(response["diagnostics"]), worker.MAX_DIAGNOSTICS)
        self.assertEqual(response["omittedDiagnostics"], 500 - len(response["diagnostics"]))
        self.assertLessEqual(len(json.dumps(response, ensure_ascii=False).encode()), worker.MAX_REPLY)
        self.assertTrue(all(len(item["message"]) <= 1000 for item in response["diagnostics"]))

    def test_private_authoring_preserves_safe_structural_evidence_and_redacts_official_text(self):
        secret, findings = private_text_issues("Questionnaire")
        self.validator.engine.validate.return_value = outcome(*findings)
        self.validator.questionnaire_rules.return_value = [
            SimpleNamespace(rule="qg-structural", severity="warning", path="Questionnaire.item[0]", message="Local rule finding")
        ]
        self.assertIn(secret, json.dumps(self.validate()[1]))
        self.validator.terminology = Mock()
        status, response = self.validate()
        self.assertEqual((status, response["status"]), (422, "invalid"))
        self.assertNotIn(secret, json.dumps(response))
        diagnostics = {item["rule"]: item for item in response["diagnostics"]}
        self.assertEqual(diagnostics["Inv_Failed"]["message"], "A FHIR constraint failed at this element.")
        self.assertEqual(diagnostics["Inv_Failed"]["path"], "Questionnaire.item[0]")
        self.assertEqual(diagnostics["qg-structural"]["message"], "Local rule finding")
        self.assertEqual(diagnostics["private-terminology"]["path"], "Questionnaire.item[0]")
        self.assertEqual(diagnostics["official-validation"]["path"], "")

    def test_routes_do_not_select_each_others_validation(self):
        methods = ("validate", "validate_questionnaire", "validate_questionnaire_response", "validate_response_structure",
                   "validate_task_observation_exchange")
        for path, selected in zip(worker.ROUTES, methods, strict=True):
            with self.subTest(path=path):
                handler = object.__new__(worker.Handler)
                handler.path = path
                handler.headers = Message()
                handler.headers["Content-Length"] = "2"
                handler.headers["Content-Type"] = "application/fhir+json"
                handler.rfile = io.BytesIO(b'{}')
                handler.connection = Mock()
                handler.server = Mock()
                validator = object.__new__(worker.Validator)
                validator.engine = Mock(ready=True)
                for method in methods:
                    setattr(validator, method, Mock(return_value=(200, {})))
                handler.server.validator = validator
                handler.send_result = Mock()
                with patch.object(worker.signal, "alarm"):
                    handler.do_POST()
                getattr(validator, selected).assert_called_once_with(b'{}')
                for other in set(methods) - {selected}:
                    getattr(validator, other).assert_not_called()


def file_outcome(path, *issues):
    return {"resourceType": "OperationOutcome", "extension": [{"url": worker.FILE_EXTENSION, "valueString": str(path)}],
            "issue": list(issues) or [official_issue("information", "All_OK", "QuestionnaireResponse")]}


class QuestionnaireResponseValidationTests(unittest.TestCase):
    def setUp(self):
        self.validator = object.__new__(worker.Validator)
        self.validator.manifest = {"contractRevision": "pinned", "guides": [{"file": "reviewed.tgz"}]}
        self.validator.identity = "sha256:pinned"
        self.validator.assets = Path("/synthetic/assets")
        self.validator.home = Path("/synthetic/home")
        self.validator.engine = Mock()
        self.questionnaire = b'{"resourceType" : "Questionnaire", "meta":{"profile":["' + worker.QUESTIONNAIRE_PROFILE.encode() + b'"]}, "x": 1.50}'
        self.response = b'{"resourceType":"QuestionnaireResponse","meta":{"profile":["' + worker.RESPONSE_PROFILE.encode() + b'"]}}'

    def raw(self, questionnaire=None, response=None):
        return (worker.PAIR_PREFIX.encode() + (questionnaire or self.questionnaire) + worker.PAIR_INFIX.encode()
                + (response or self.response) + worker.PAIR_SUFFIX.encode())

    def test_framing_yields_the_exact_bytes_of_both_documents(self):
        self.assertEqual(worker.pair_documents(self.raw()), [self.questionnaire, self.response])
        tricky = b'{"resourceType":"Questionnaire","text":"},{\\"resource\\":"}'
        self.assertEqual(worker.pair_documents(self.raw(questionnaire=tricky))[0], tricky)
        padded = b"\n " + self.questionnaire + b"\r\n"
        self.assertEqual(worker.pair_documents(self.raw(questionnaire=padded, response=self.response + b"\n")),
                         [padded, self.response + b"\n"])

    def test_validates_both_documents_in_one_process_and_maps_paths(self):
        outcomes = [file_outcome("q"), file_outcome("r", official_issue("error", "Questionnaire_QR_Item_Missing", "QuestionnaireResponse.item[0]"),
                                                    official_issue("warning", "Synthetic", "Questionnaire.item[0]"))]
        with patch.object(self.validator, "pair_outcomes", return_value=outcomes) as run:
            raw = self.raw()
            status, response = self.validator.validate_questionnaire_response(raw)
        run.assert_called_once_with([self.questionnaire, self.response])
        self.assertEqual((status, response["status"], response["purpose"]), (422, "invalid", "questionnaire-response"))
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual([item["path"] for item in response["diagnostics"] if item["severity"] != "information"],
                         ["QuestionnaireResponse.item[0]", "Questionnaire.item[0]"])

    def test_unresolved_questionnaire_is_incomplete(self):
        outcomes = [file_outcome("q"), file_outcome("r", official_issue("warning", "Questionnaire_QR_Q_NotFound", "QuestionnaireResponse"))]
        with patch.object(self.validator, "pair_outcomes", return_value=outcomes):
            status, response = self.validator.validate_questionnaire_response(self.raw())
        self.assertEqual((status, response["status"]), (422, "incomplete"))

    def test_rejects_other_shapes_without_running_the_validator(self):
        cases = [
            b'{"x":1,"x":2}',
            json.dumps({"resourceType": "Bundle", "type": "collection", "entry": [{"resource": json.loads(self.questionnaire)},
                                                                                 {"resource": json.loads(self.response)}]}).encode(),
            self.raw(questionnaire=self.response, response=self.questionnaire),
            self.raw(response=b'{"resourceType":"QuestionnaireResponse"}'),
            self.raw()[:-3] + b'}],"id":"x"}',
            worker.PAIR_PREFIX.encode() + self.questionnaire + worker.PAIR_SUFFIX.encode(),
        ]
        with patch.object(self.validator, "pair_outcomes") as run:
            for raw in cases:
                with self.subTest(prefix=raw[:60]):
                    status, response = self.validator.validate_questionnaire_response(raw)
                    self.assertEqual((status, response["status"], response["diagnostics"][0]["rule"]), (422, "invalid", "pair-input"))
            run.assert_not_called()

    def test_validator_failure_is_unavailable(self):
        for error in (OSError("private"), ValueError("private"), subprocess.TimeoutExpired("java", 1),
                      worker.http.client.BadStatusLine("private")):
            with self.subTest(error=type(error).__name__), patch.object(self.validator, "pair_outcomes", side_effect=error):
                status, response = self.validator.validate_questionnaire_response(self.raw())
                self.assertEqual((status, response["status"], response["diagnostics"]), (503, "unavailable", []))

    def test_pair_timeout_logs_only_fixed_classifications(self):
        self.configure_pair_engine()
        self.validator.engine.ready = False
        self.validator.engine.idle_after_pair = False
        response = dict(json.loads(self.response), id="fixture-payload-marker")
        raw = self.raw(response=json.dumps(response).encode())
        timeout = subprocess.TimeoutExpired(["java", "fixture-command-marker"], worker.TIMEOUT,
                                            output=b"fixture-java-output", stderr=b"fixture-java-error")
        logs = io.StringIO()
        reply = Mock()
        with patch.object(worker.subprocess, "run", side_effect=timeout), redirect_stderr(logs):
            self.validator.respond(worker.ROUTES[2], raw, reply)
        reply.assert_called_once_with(503, self.validator.report(raw, "questionnaire-response", "unavailable")[1])
        self.validator.engine.start.assert_not_called()
        pair, = logs.getvalue().splitlines()
        self.assertRegex(pair, r"^Validator pair stage=validate outcome=child-timeout elapsed_ms=\d+ child_ms=\d+$")
        self.assertNotIn(hashlib.sha256(raw).hexdigest(), logs.getvalue())

    def test_consecutive_pairs_leave_the_shared_engine_idle_until_needed(self):
        validator = self.validator
        validator.engine = worker.Engine(validator.assets, validator.manifest, validator.home)
        outcomes = [file_outcome("q"), file_outcome("r")]
        deliver = Mock()
        with patch.object(validator, "run_pair", return_value=outcomes) as pair, \
                patch.object(validator.engine, "start") as start:
            self.assertFalse(validator.healthy())
            for _ in range(2):
                validator.respond(worker.ROUTES[2], self.raw(), deliver)
                self.assertTrue(validator.healthy())
                self.assertFalse(validator.engine.ready)
            self.assertEqual(pair.call_count, 2)
            self.assertEqual([args[0] for args, _ in deliver.call_args_list], [200, 200])
            start.assert_not_called()

            start.side_effect = OSError("synthetic startup failure")
            with patch.object(worker.signal, "alarm"):
                validator.respond(worker.ROUTES[3], self.response, deliver)
            start.assert_called_once_with()
            self.assertEqual(deliver.call_args.args[0], 503)
            self.assertFalse(validator.healthy())

    def test_failed_pair_defers_recovery_and_a_following_pair_can_succeed(self):
        validator = self.validator
        validator.engine = worker.Engine(validator.assets, validator.manifest, validator.home)
        outcomes = [file_outcome("q"), file_outcome("r")]
        deliver = Mock()
        with patch.object(validator, "run_pair", side_effect=[outcomes, OSError(), outcomes]), \
                patch.object(validator.engine, "start") as start:
            for status in (200, 503, 200):
                validator.respond(worker.ROUTES[2], self.raw(), deliver)
                self.assertEqual(deliver.call_args.args[0], status)
                self.assertEqual(validator.healthy(), status == 200)
            start.assert_not_called()

    def test_private_pair_uses_the_same_redaction(self):
        secret, findings = private_text_issues("QuestionnaireResponse")
        outcomes = [file_outcome("q"), file_outcome("r", *findings)]
        self.validator.terminology = Mock()
        with patch.object(self.validator, "pair_outcomes", return_value=outcomes):
            status, response = self.validator.validate_questionnaire_response(self.raw())
        self.assertEqual((status, response["status"]), (422, "invalid"))
        self.assertNotIn(secret, json.dumps(response))
        self.assertIn("private-terminology", [item["rule"] for item in response["diagnostics"]])
        self.assertEqual(response["diagnostics"][0]["path"], "QuestionnaireResponse.item[0]")

    def test_private_pair_keeps_identifier_error_locations_and_refuses_the_pair(self):
        paths = ["QuestionnaireResponse.identifier.system", "QuestionnaireResponse.subject.identifier.system"]
        findings = [official_issue("error", "Synthetic_Identifier_Policy", path, "private display") for path in paths]
        self.validator.terminology = Mock()
        with patch.object(self.validator, "pair_outcomes", return_value=[file_outcome("q"), file_outcome("r", *findings)]):
            status, result = self.validator.validate_questionnaire_response(self.raw())
        self.assertEqual((status, result["status"]), (422, "invalid"))
        self.assertEqual([item["path"] for item in result["diagnostics"] if item["severity"] == "error"], paths)
        self.assertNotIn("private display", json.dumps(result))

    def configure_pair_engine(self):
        engine = worker.Engine(self.validator.assets, self.validator.manifest, self.validator.home)
        self.validator.engine.command = engine.command
        self.validator.engine.child_environment = engine.child_environment

    def run_pair(self, returncode=0, outcome=None, write=True):
        self.configure_pair_engine()

        def run(command, **kwargs):
            paths = [Path(argument) for argument in command if argument.endswith(".json") and "questionnaire" in argument or argument.endswith("2-response.json")]
            self.assertEqual([path.read_bytes() for path in paths], [self.questionnaire, self.response])
            self.assertEqual(kwargs["timeout"], worker.TIMEOUT)
            self.assertIs(kwargs["stdout"], subprocess.DEVNULL)
            self.assertIs(kwargs["stderr"], subprocess.DEVNULL)
            self.assertIn("-no-http-access", command)
            self.assertEqual(command[command.index("-tx") + 1], "n/a")
            output = Path(command[command.index("-output") + 1])
            if write:
                value = outcome(paths) if outcome else {"resourceType": "Bundle", "type": "collection",
                                                        "entry": [{"resource": file_outcome(path)} for path in paths]}
                output.write_text(json.dumps(value))
            return SimpleNamespace(returncode=returncode)
        with patch.object(worker.subprocess, "run", side_effect=run):
            return self.validator.pair_outcomes([self.questionnaire, self.response])

    def test_offline_process_stops_the_engine_and_requires_attributed_outcomes(self):
        outcomes = self.run_pair()
        self.validator.engine.close.assert_called_once()
        self.validator.engine.start.assert_not_called()
        self.assertEqual(len(outcomes), 2)
        error = official_issue("error", "Synthetic", "QuestionnaireResponse")
        self.assertEqual(len(self.run_pair(1, lambda paths: {"resourceType": "Bundle", "entry": [
            {"resource": file_outcome(paths[0])}, {"resource": file_outcome(paths[1], error)}]})), 2)
        failures = [
            dict(returncode=2), dict(write=False), dict(returncode=1),
            dict(outcome=lambda paths: {"resourceType": "Bundle", "entry": [{"resource": file_outcome(paths[1])}, {"resource": file_outcome(paths[0])}]}),
            dict(outcome=lambda paths: {"resourceType": "Bundle", "entry": [{"resource": file_outcome(paths[0])}]}),
            dict(outcome=lambda paths: {"resourceType": "Bundle", "entry": [{"resource": file_outcome(paths[0])},
                                                                            {"resource": {"resourceType": "OperationOutcome", "issue": []}}]}),
        ]
        for failure in failures:
            with self.subTest(failure=failure), self.assertRaises(ValueError):
                self.run_pair(**failure)

    def test_pair_refuses_extra_or_non_object_java_outcome_entries(self):
        for entries in (
            lambda q, r: [q, None, r],
            lambda q, r: [q, {}, r],
            lambda q, r: [q, None],
        ):
            with self.subTest(entries=entries), self.assertRaisesRegex(ValueError, "Validator result unavailable"):
                self.run_pair(outcome=lambda paths: {"resourceType": "Bundle", "entry": entries(
                    {"resource": file_outcome(paths[0])}, {"resource": file_outcome(paths[1])})})

    def test_engine_stays_stopped_until_the_result_is_delivered(self):
        def timeout(*_args, **_kwargs):
            raise subprocess.TimeoutExpired("java", worker.TIMEOUT)
        for outcome in ("success", "unusable", "timeout"):
            with self.subTest(outcome=outcome):
                self.validator.engine = Mock()
                if outcome == "success":
                    self.run_pair()
                elif outcome == "unusable":
                    with self.assertRaises(ValueError):
                        self.run_pair(returncode=2)
                else:
                    self.configure_pair_engine()
                    with patch.object(worker.subprocess, "run", side_effect=timeout), \
                            self.assertRaises(subprocess.TimeoutExpired):
                        self.validator.pair_outcomes([self.questionnaire, self.response])
                self.assertEqual([name for name, _, _ in self.validator.engine.mock_calls], ["close"])

    def test_framing_breakout_makes_the_framed_bundle_invalid_json(self):
        questionnaire = b'{"resourceType":"Questionnaire","meta":{"profile":["' + worker.QUESTIONNAIRE_PROFILE.encode() + b'"]},"title":"abc'
        response = b'"}},{"resource":' + self.response
        with patch.object(self.validator, "pair_outcomes") as run:
            status, result = self.validator.validate_questionnaire_response(self.raw(questionnaire, response))
        self.assertEqual((status, result["status"], result["diagnostics"][0]["rule"]), (422, "invalid", "pair-input"))
        run.assert_not_called()


class TaskObservationExchangeTests(unittest.TestCase):
    class ProducerError(Exception):
        pass

    def setUp(self):
        self.validator = object.__new__(worker.Validator)
        self.validator.manifest = {"contractRevision": "pinned"}
        self.validator.identity = "sha256:pinned"
        self.validator.terminology = Mock()
        self.validator.adapter_profiles = set()
        self.validator.engine = Mock()
        self.validator.pair_outcomes = Mock(return_value=[outcome(), outcome()])
        self.producer_check = Mock()
        self.questionnaire = {
            "resourceType": "Questionnaire", "meta": {"profile": [worker.QUESTIONNAIRE_PROFILE]},
            "url": "https://site.trove.test/Questionnaire/vitals", "version": "1.0.0",
        }
        self.response = {"resourceType": "QuestionnaireResponse", "meta": {"profile": [worker.RESPONSE_PROFILE]},
                         "questionnaire": self.questionnaire["url"] + "|1.0.0"}
        self.exchange = {"resourceType": "Bundle", "type": "collection", "meta": {"profile": ["active"]},
                         "entry": [{"resource": self.response}, {"resource": {"resourceType": "Observation"}}]}
        self.enterContext(patch.dict(worker.sys.modules, {
            "Scripts.canonical_json": SimpleNamespace(loads_lossless=Mock()),
            "Scripts.producer_validation.context": SimpleNamespace(EXCHANGE_BUNDLE_PROFILE="active", RETRACTION_BUNDLE_PROFILE="retraction"),
            "Scripts.producer_validation.exchange_bundle": SimpleNamespace(
                validate_exchange_bundle=self.producer_check, validate_resource_profile_claims=Mock()),
            "Scripts.producer_validation.external_validator": SimpleNamespace(reject_validator_errors=self.reject_errors),
            "Scripts.producer_validation.diagnostics": SimpleNamespace(ProducerValidationError=self.ProducerError),
        }))

    def reject_errors(self, value, _label):
        if any(issue["severity"] in ("error", "fatal") for issue in value["issue"]):
            raise self.ProducerError()

    def framed(self):
        q = json.dumps(self.questionnaire).encode()
        # Preserve input whitespace as well as the exact JSON numeric lexemes.
        b = b"\n " + json.dumps(self.exchange).encode() + b"\n"
        return [q, b], worker.PAIR_PREFIX.encode() + q + worker.PAIR_INFIX.encode() + b + worker.PAIR_SUFFIX.encode()

    def test_authorized_context_runs_the_exact_two_files_and_acknowledges_the_envelope(self):
        documents, raw = self.framed()
        status, result = self.validator.validate_task_observation_exchange(raw)
        self.assertEqual(status, 200)
        self.assertEqual(result, {"valid": True, "purpose": "task-observation-exchange",
                                  "sha256": hashlib.sha256(raw).hexdigest(), "contractRevision": "pinned",
                                  "validatorIdentity": "sha256:pinned"})
        self.validator.pair_outcomes.assert_called_once_with(documents)
        worker.sys.modules["Scripts.canonical_json"].loads_lossless.assert_called_once_with(documents[1])
        self.validator.engine.validate.assert_not_called()

    def test_legacy_worker_cannot_issue_receipt_context_admission(self):
        self.validator.terminology = None
        _, raw = self.framed()
        status, result = self.validator.validate_task_observation_exchange(raw)
        self.assertEqual((status, result["valid"], result["code"]), (503, False, "validator_unavailable"))
        self.validator.pair_outcomes.assert_not_called()

    def test_wrong_or_ambiguous_questionnaire_is_rejected_before_java(self):
        versions = ("|1.0.1", "", "|1.0.0#fragment")
        for suffix in versions:
            with self.subTest(suffix=suffix):
                self.response["questionnaire"] = self.questionnaire["url"] + suffix
                self.assertEqual(self.validator.validate_task_observation_exchange(self.framed()[1])[0], 422)
        self.response["questionnaire"] = self.questionnaire["url"] + "|1.0.0"
        self.exchange["entry"].append({"resource": self.response})
        self.assertEqual(self.validator.validate_task_observation_exchange(self.framed()[1])[0], 422)
        self.exchange["entry"].pop()
        self.exchange["entry"].append({"resource": self.questionnaire})
        self.assertEqual(self.validator.validate_task_observation_exchange(self.framed()[1])[0], 422)
        self.exchange["entry"].pop()
        self.response["contained"] = [self.questionnaire]
        self.assertEqual(self.validator.validate_task_observation_exchange(self.framed()[1])[0], 422)
        self.validator.pair_outcomes.assert_not_called()

    def test_retraction_cannot_use_receipt_context(self):
        for profiles in (["retraction"], ["active", "retraction"]):
            self.exchange["meta"]["profile"] = profiles
            status, result = self.validator.validate_task_observation_exchange(self.framed()[1])
            self.assertEqual((status, result["code"]), (422, "invalid_fhir"))
        self.validator.pair_outcomes.assert_not_called()

    def test_nested_unresolved_questionnaire_or_other_skipped_check_stays_unavailable(self):
        for rule in ("Questionnaire_QR_Q_NotFound", "Terminology_TX_Binding_NoServer"):
            with self.subTest(rule=rule):
                warning = official_issue("warning", rule, "Bundle.entry[1].resource")
                self.validator.pair_outcomes.return_value = [outcome(), outcome(warning)]
                status, result = self.validator.validate_task_observation_exchange(self.framed()[1])
                self.assertEqual((status, result["valid"], result["code"]), (503, False, "validator_unavailable"))

    def test_actual_validation_error_in_either_file_refuses_admission(self):
        invalid = outcome(official_issue("error", "Inv_Failed", "Questionnaire"))
        for results in ([invalid, outcome()], [outcome(), invalid]):
            self.validator.pair_outcomes.return_value = results
            status, result = self.validator.validate_task_observation_exchange(self.framed()[1])
            self.assertEqual((status, result["code"]), (422, "invalid_fhir"))


class ResponseStructureValidationTests(unittest.TestCase):
    def setUp(self):
        self.validator = object.__new__(worker.Validator)
        self.validator.manifest = {"contractRevision": "pinned"}
        self.validator.identity = "sha256:pinned"
        self.validator.engine = Mock()
        self.validator.engine.validate.return_value = outcome(
            official_issue("error", "Questionnaire_QR_Q_NotFound", "QuestionnaireResponse.questionnaire"))
        self.resource = {"resourceType": "QuestionnaireResponse", "meta": {"profile": [worker.RESPONSE_PROFILE]},
                         "status": "completed", "questionnaire": "https://example.org/Questionnaire/q|1.0.0"}

    def validate(self, raw=None):
        raw = raw if raw is not None else json.dumps(self.resource).encode()
        status, response = self.validator.validate_response_structure(raw)
        self.assertEqual(response["purpose"], "questionnaire-response-structure")
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual((response["contractRevision"], response["validatorIdentity"]), ("pinned", "sha256:pinned"))
        self.assertNotIn("diagnostics", response)
        self.assertLess(len(json.dumps(response)), 2048)
        return status, response

    def test_engine_validates_exact_bytes_and_ignores_only_the_unresolved_questionnaire(self):
        status, response = self.validate()
        self.assertEqual((status, response["valid"], response.get("code")), (200, True, None))
        self.validator.engine.validate.assert_called_once_with(json.dumps(self.resource).encode())

    def test_any_other_engine_error_is_invalid(self):
        for severity in ("error", "fatal"):
            with self.subTest(severity=severity):
                self.validator.engine.validate.return_value = outcome(
                    official_issue(severity, "Type_Specific_Checks_DT_DateTime_Valid", "QuestionnaireResponse.authored"))
                status, response = self.validate()
                self.assertEqual((status, response["valid"], response["code"]), (422, False, "invalid_fhir"))

    def test_a_check_the_engine_could_not_run_is_unavailable(self):
        self.validator.engine.validate.return_value = outcome(
            official_issue("error", "Terminology_TX_ValueSet_NotFound", "QuestionnaireResponse.item[0].answer[0].valueCoding"))
        status, response = self.validate()
        self.assertEqual((status, response["valid"], response["code"]), (503, False, "validator_unavailable"))

    def test_a_check_the_engine_could_not_run_is_unavailable_at_any_severity(self):
        for severity in ("warning", "information"):
            with self.subTest(severity=severity):
                self.validator.engine.validate.return_value = outcome(
                    official_issue(severity, "VALIDATION_VAL_PROFILE_UNKNOWN_ERROR", "QuestionnaireResponse.meta.profile[1]"))
                status, response = self.validate()
                self.assertEqual((status, response["valid"], response["code"]), (503, False, "validator_unavailable"))

    def test_warnings_do_not_reject(self):
        self.validator.engine.validate.return_value = outcome(official_issue("warning", "Some_Warning", "QuestionnaireResponse"))
        self.assertEqual(self.validate()[0], 200)

    def test_rejects_other_shapes_without_running_the_engine(self):
        cases = [b'{"resourceType":"QuestionnaireResponse","resourceType":"QuestionnaireResponse"}', b'not json',
                 json.dumps(dict(self.resource, resourceType="Questionnaire")).encode(),
                 json.dumps(dict(self.resource, meta={})).encode()]
        for raw in cases:
            with self.subTest(raw=raw):
                status, response = self.validate(raw)
                self.assertEqual((status, response["valid"]), (422, False))
                self.assertIn(response["code"], ("invalid_json", "invalid_fhir"))
        self.validator.engine.validate.assert_not_called()

    def test_engine_failure_is_unavailable(self):
        for failure in (OSError(), ValueError(), subprocess.SubprocessError()):
            with self.subTest(failure=failure):
                self.validator.engine.validate.side_effect = failure
                status, response = self.validate()
                self.assertEqual((status, response["code"]), (503, "validator_unavailable"))


class DiagnosticTests(unittest.TestCase):
    def test_translation_language_follows_primitive_extensions_only_into_one_translation(self):
        resource = {"item": [{"_text": {"extension": [
            {"url": worker.TRANSLATION, "extension": [{"url": "lang", "valueCode": "ar"}, {"url": "content", "valueString": "x"}]},
            {"url": "other", "extension": [{"url": "lang", "valueCode": "fr"}]},
        ]}}]}
        self.assertEqual(worker.translation_language(resource, "Questionnaire.item[0].text.extension[0]"), "ar")
        self.assertEqual(worker.translation_language(resource, "Questionnaire.item[0].text.extension[0].extension[1]"), "ar")
        coded = {"item": [{"answerOption": [{"valueCoding": {"_display": resource["item"][0]["_text"]}}]}]}
        self.assertEqual(worker.translation_language(
            coded, "Questionnaire.item[0].answerOption[0].value.ofType(Coding).display.extension[0].extension[0].value.ofType(code)"), "ar")
        for path in ("Questionnaire.item[0].text", "Questionnaire.item[0].text.extension[1]", "Questionnaire.item[3]",
                     "Questionnaire.item[x]", "", "Line[1] Col[2]"):
            self.assertIsNone(worker.translation_language(resource, path))

    def test_issue_without_message_id_uses_its_code(self):
        result = worker.issue_diagnostic({"severity": "fatal", "code": "structure", "location": ["Questionnaire"]}, {})
        self.assertEqual((result["severity"], result["rule"], result["path"], result["message"]), ("error", "structure", "Questionnaire", "structure"))


class StrictJSONTests(unittest.TestCase):
    def test_rejects_ambiguous_or_unbounded_serializations(self):
        cases = [
            b'{"x":1,"x":2}', b'{"x":1,"\\u0078":2}', b'\xef\xbb\xbf{}', b'"\xff"',
            b'{"x":NaN}', b'{"x":Infinity}', b'{"x":-Infinity}', b'{"x":1e999}',
            b'{"x":"\\ud800"}', b"[" * 65 + b"0" + b"]" * 65, b"x" * (worker.MAX_BODY + 1),
        ]
        for raw in cases:
            with self.subTest(raw_prefix=raw[:20]), self.assertRaises((ValueError, UnicodeError)):
                worker.strict_json(raw)

    def test_larger_complete_json_and_exact_hard_boundary(self):
        for size in (5 * 1024 * 1024, worker.MAX_BODY):
            raw = b'{"x":"' + b'a' * (size - 8) + b'"}'
            self.assertEqual(len(raw), size)
            self.assertEqual(len(worker.strict_json(raw)["x"]), size - 8)
        with self.assertRaises(worker.InvalidJSON):
            worker.strict_json(raw + b' ')

    def test_accepts_valid_escaping_and_finite_numbers(self):
        value = worker.strict_json(b'{"x":"[\\\"{", "y":1.234, "z":"\\ud83d\\ude00"}')
        self.assertEqual(str(value["y"]), "1.234")
        self.assertEqual(value["z"], "😀")

    def test_event_response_is_digest_bound_and_has_no_input(self):
        validator = object.__new__(worker.Validator)
        validator.manifest = {"contractRevision": "pinned"}
        validator.identity = "sha256:pinned"
        raw = b'{"private":"do not echo"}'
        response = validator.response(raw, code="invalid_fhir")
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())
        self.assertFalse(response["valid"])
        self.assertNotIn("do not echo", json.dumps(response))
        self.assertLess(len(json.dumps(response)), 2048)

    def test_no_shell_or_network_fallback_in_process_boundary(self):
        source = Path(worker.__file__).read_text()
        self.assertNotIn("shell=True", source)
        self.assertIn('"-no-http-access"', source)
        self.assertIn("stdout=subprocess.DEVNULL", source)
        self.assertIn("stderr=subprocess.DEVNULL", source)
        self.assertIn("timeout=TIMEOUT", source)

    def test_checked_in_manifest_matches_worker_bytes(self):
        path = Path(worker.__file__)
        manifest = json.loads(path.with_name("manifest.json").read_bytes())
        self.assertEqual(manifest["workerSHA256"], hashlib.sha256(path.read_bytes()).hexdigest())

    def test_changed_worker_identity_prevents_startup(self):
        with tempfile.TemporaryDirectory() as directory:
            assets = Path(directory)
            (assets / "manifest.json").write_text(json.dumps({"workerSHA256": "0" * 64}))
            with self.assertRaisesRegex(ValueError, "Worker checksum mismatch"):
                worker.Validator(assets)

    def test_handler_initializes_and_clears_total_read_deadline(self):
        handler = object.__new__(worker.Handler)
        handler.connection = Mock()
        with patch.object(socketserver.StreamRequestHandler, "setup"), patch.object(worker.signal, "signal") as install, \
                patch.object(worker.signal, "alarm") as alarm:
            handler.setup()
            install.assert_called_once()
            alarm.assert_called_once_with(10)
        with patch.object(socketserver.StreamRequestHandler, "finish"), patch.object(worker.signal, "alarm") as alarm:
            handler.finish()
            alarm.assert_called_once_with(0)

    def test_malformed_official_outcome_is_unavailable_not_input_rejection(self):
        for value in ({}, {"issue": []}, {"issue": None}, {"issue": [None]}, {"issue": [{"severity": "unknown"}]}):
            self.assertFalse(worker.outcome_has_valid_issues(value))
        self.assertTrue(worker.outcome_has_valid_issues({"issue": [{"severity": "error"}]}))

    def test_framing_rejections_never_invoke_validator(self):
        cases = [
            ([('Content-Length', '2'), ('Transfer-Encoding', 'chunked')], 400),
            ([('Content-Length', '2'), ('Content-Length', '2')], 400),
            ([('Content-Length', '9' * 100)], 413),
            ([('Content-Length', str(worker.MAX_BODY + 1))], 413),
            ([('Content-Length', '2'), ('Content-Type', 'application/json')], 415),
        ]
        for headers, status in cases:
            with self.subTest(headers=headers):
                handler = object.__new__(worker.Handler)
                handler.path = '/validate'
                handler.headers = Message()
                for name, value in headers:
                    handler.headers[name] = value
                handler.rfile = io.BytesIO(b'{}')
                handler.server = Mock()
                handler.send_result = Mock()
                handler.do_POST()
                self.assertEqual(handler.send_result.call_args.args[0], status)
                handler.server.validator.validate.assert_not_called()

    def test_health_accepts_a_ready_or_intentionally_idle_engine(self):
        handler = object.__new__(worker.Handler)
        validator = object.__new__(worker.Validator)
        validator.engine = Mock()
        validator.validate = Mock()
        handler.server = SimpleNamespace(validator=validator)
        handler.send_result = Mock()
        for path, ready, idle, status in (
            ("/health", True, False, 200),
            ("/health", False, True, 200),
            ("/health", False, False, 503),
            ("/stop", True, False, 404),
        ):
            handler.path = path
            handler.server.validator.engine.ready = ready
            handler.server.validator.engine.idle_after_pair = idle
            handler.do_GET()
            handler.send_result.assert_called_with(status, {"ready": status == 200})
        handler.server.validator.validate.assert_not_called()


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.engine = worker.Engine(Path("/synthetic/assets"), {"guides": []}, Path("/synthetic/home"))
        self.process = Mock()
        self.process.poll.return_value = None
        self.engine.process = self.process
        self.engine.port = 8081
        self.outcome = {"resourceType": "OperationOutcome", "issue": [{"severity": "information", "code": "informational"}]}
        self.connection = Mock()
        self.response = self.connection.getresponse.return_value
        self.response.status = 200
        self.response.read.return_value = json.dumps(self.outcome).encode()
        client = patch.object(worker.http.client, "HTTPConnection", return_value=self.connection)
        self.client = client.start()
        alarm = patch.object(worker.signal, "alarm")
        self.alarm = alarm.start()
        self.addCleanup(client.stop)
        self.addCleanup(alarm.stop)

    def test_reuses_one_engine_and_only_forwards_fixed_validation_parameters(self):
        with patch.object(self.engine, "start") as start:
            for raw in (b'{"first":1}', b'{"second":2}'):
                self.assertEqual(self.engine.validate(raw), self.outcome)
                self.connection.request.assert_called_with("POST", "/validateResource", body=raw,
                    headers={"Content-Type": "application/fhir+json", "Accept": "application/fhir+json"})
            start.assert_not_called()
        self.assertIs(self.engine.process, self.process)
        self.process.terminate.assert_not_called()
        self.client.assert_called_with("127.0.0.1", 8081, timeout=worker.TIMEOUT)
        self.response.read.assert_called_with(worker.MAX_OUTCOME + 1)
        self.assertEqual([call.args[0] for call in self.alarm.call_args_list], [worker.TIMEOUT, 0, worker.TIMEOUT, 0])

    def test_timeout_discards_engine_and_clears_deadline(self):
        self.connection.getresponse.side_effect = TimeoutError()
        with self.assertRaises(TimeoutError):
            self.engine.validate(b'{}')
        self.process.terminate.assert_called_once()
        self.process.wait.assert_called_once_with(timeout=5)
        self.assertIsNone(self.engine.process)
        self.assertFalse(self.engine.ready)
        self.connection.close.assert_called_once()
        self.alarm.assert_called_with(0)

    def test_malformed_or_oversized_outcome_discards_engine(self):
        for body in (b'{}', b'[]', b'{"resourceType":"OperationOutcome","issue":[]}',
                     b'{"resourceType":"OperationOutcome","issue":[{"severity":"unknown"}]}',
                     b'{"x":1,"x":2}', b'x' * (worker.MAX_OUTCOME + 1)):
            with self.subTest(prefix=body[:40]):
                self.engine.process = self.process
                self.engine.port = 8081
                self.response.read.return_value = body
                with self.assertRaises(ValueError):
                    self.engine.validate(b'{}')
                self.assertFalse(self.engine.ready)

    def test_non_success_or_redirect_is_not_a_validation_result(self):
        for status in (301, 400, 422, 500):
            with self.subTest(status=status):
                self.engine.process = self.process
                self.engine.port = 8081
                self.response.status = status
                with self.assertRaises(ValueError):
                    self.engine.validate(b'{}')
                self.assertFalse(self.engine.ready)

    def test_error_outcome_keeps_engine_usable(self):
        self.outcome["issue"][0]["severity"] = "error"
        self.response.read.return_value = json.dumps(self.outcome).encode()
        self.assertEqual(self.engine.validate(b'{}'), self.outcome)
        self.process.terminate.assert_not_called()

    def test_termination_escalates_but_never_forgets_a_live_process(self):
        self.process.wait.side_effect = subprocess.TimeoutExpired("java", 5)
        with self.assertRaises(subprocess.TimeoutExpired):
            self.engine.close()
        self.process.kill.assert_called_once()
        self.assertIs(self.engine.process, self.process)
        self.assertFalse(self.engine.ready)

    def test_a_later_request_restarts_a_discarded_engine(self):
        self.engine.process = None
        self.engine.port = None
        def started():
            self.engine.process = self.process
            self.engine.port = 8081
        with patch.object(self.engine, "start", side_effect=started) as start:
            self.engine.validate(b'{}')
            start.assert_called_once()

    def test_start_uses_only_pinned_packages_and_loopback_readiness(self):
        self.engine.manifest = {"guides": [{"file": "reviewed.tgz"}]}
        reservation = Mock()
        reservation.getsockname.return_value = ("127.0.0.1", 8123)
        self.response.status = 405
        self.response.read.return_value = b"Method not allowed"
        with patch.object(worker.socket, "socket") as socket, \
                patch.object(worker.subprocess, "Popen", return_value=self.process) as popen:
            socket.return_value.__enter__.return_value = reservation
            self.engine.start()
        reservation.bind.assert_called_once_with(("127.0.0.1", 0))
        self.assertEqual(popen.call_args.args[0], [
            "java", "-Xmx1400m", "-Djava.net.preferIPv4Stack=true", "-Duser.home=/synthetic/home",
            "-jar", "/synthetic/assets/validator_cli.jar", "server", "8123",
            "-version", "4.0.1", "-tx", "n/a", "-no-http-access", "-ig", "/synthetic/assets/packages/reviewed.tgz"
        ])
        self.connection.request.assert_called_once_with("GET", "/validateResource")
        self.assertTrue(self.engine.ready)

    def test_start_reaps_an_engine_that_exits_before_readiness(self):
        self.engine.process = None
        self.process.poll.return_value = 1
        with patch.object(worker.socket, "socket"), \
                patch.object(worker.subprocess, "Popen", return_value=self.process):
            with self.assertRaisesRegex(ValueError, "initialization failed"):
                self.engine.start()
        self.process.wait.assert_called_once_with(timeout=5)
        self.assertFalse(self.engine.ready)
        self.assertIsNone(self.engine.process)



class RecordValidationTests(unittest.TestCase):
    def test_original_number_tokens_reach_identity_validation_and_official_engine(self):
        validator = object.__new__(worker.Validator)
        validator.manifest = {"contractRevision": "pinned"}
        validator.identity = "sha256:pinned"
        validator.adapter_profiles = {"synthetic-profile"}
        validator.engine = Mock()
        raw = b'{"meta":{"profile":["active"]},"value":72.0000,"exponent":1e+02}'
        lossless = object()
        parse = Mock(return_value=lossless)
        graph = Mock()
        error = type("ProducerValidationError", (Exception,), {})
        with patch.dict(worker.sys.modules, {
            "Scripts.canonical_json": SimpleNamespace(loads_lossless=parse),
            "Scripts.producer_validation.context": SimpleNamespace(EXCHANGE_BUNDLE_PROFILE="active", RETRACTION_BUNDLE_PROFILE="retraction"),
            "Scripts.producer_validation.exchange_bundle": SimpleNamespace(
                validate_exchange_bundle=graph, validate_resource_profile_claims=Mock()),
            "Scripts.producer_validation.external_validator": SimpleNamespace(reject_validator_errors=Mock()),
            "Scripts.producer_validation.diagnostics": SimpleNamespace(ProducerValidationError=error),
        }):
            status, response = validator.validate(raw)
        self.assertEqual(status, 200)
        self.assertTrue(response["valid"])
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())
        parse.assert_called_once_with(raw)
        self.assertIs(graph.call_args.kwargs["lossless_resource"], lossless)
        self.assertEqual(str(graph.call_args.args[0]["value"]), "72.0000")
        validator.engine.validate.assert_called_once_with(raw)

    def test_exchange_refuses_skipped_checks_only_in_private_mode(self):
        validator = object.__new__(worker.Validator)
        validator.manifest = {"contractRevision": "pinned"}
        validator.identity = "sha256:pinned"
        validator.adapter_profiles = set()
        finding = official_issue("warning", "first-diagnostic", "Bundle")
        finding["extension"] += official_issue("warning", "Terminology_TX_Binding_NoServer", "Bundle")["extension"]
        validator.engine = Mock()
        validator.engine.validate.return_value = outcome(finding)
        raw = b'{"meta":{"profile":["active"]}}'
        with patch.dict(worker.sys.modules, {
            "Scripts.canonical_json": SimpleNamespace(loads_lossless=Mock()),
            "Scripts.producer_validation.context": SimpleNamespace(EXCHANGE_BUNDLE_PROFILE="active", RETRACTION_BUNDLE_PROFILE="retraction"),
            "Scripts.producer_validation.exchange_bundle": SimpleNamespace(
                validate_exchange_bundle=Mock(), validate_resource_profile_claims=Mock()),
            "Scripts.producer_validation.external_validator": SimpleNamespace(reject_validator_errors=Mock()),
            "Scripts.producer_validation.diagnostics": SimpleNamespace(ProducerValidationError=Exception),
        }):
            self.assertEqual(validator.validate(raw)[0], 200)
            validator.terminology = Mock()
            status, response = validator.validate(raw)
        self.assertEqual((status, response["code"], response["valid"]), (503, "validator_unavailable", False))
        self.assertEqual(response["sha256"], hashlib.sha256(raw).hexdigest())


class PrivateTerminologyTests(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.base = b'{"fixture":"base assets"}'
        self.database = self.directory / "Loinc_2.83.db"
        self.database.write_bytes(b"SQLite format 3\0synthetic")
        self.ucum = self.directory / "ucum-essence.xml"
        self.ucum.write_bytes(b"<synthetic/>")
        ucum_digest = hashlib.sha256(self.ucum.read_bytes()).hexdigest()
        self.enterContext(patch.object(worker, "UCUM_SHA256", ucum_digest))
        self.pin = {
            "schemaVersion": 1,
            "baseManifestSHA256": hashlib.sha256(self.base).hexdigest(),
            "serviceImage": "sha256:" + "a" * 64,
            "loinc": {"version": "2.83", "sha256": hashlib.sha256(self.database.read_bytes()).hexdigest()},
            "ucum": {"version": "2.2", "sha256": ucum_digest},
            "serviceInputs": {},
        }
        files = {
            "service-config.json": b'{"service":"synthetic"}',
            "service-library.yml": b"sources: []",
            "service-packages.json": b'{"packages":[]}',
            "default-edition-policy.json": b'{"unversioned":{"http://loinc.org":"2.83","http://unitsofmeasure.org":"2.2"}}',
            "startup-recipe.json": b'{"steps":["synthetic"]}',
        }
        for filename, contents in files.items():
            (self.directory / filename).write_bytes(contents)
            self.pin["serviceInputs"][filename] = hashlib.sha256(contents).hexdigest()
        self.manifest = self.directory / "manifest.json"

    def load(self):
        self.manifest.write_text(json.dumps(self.pin))
        return worker.PrivateTerminology(self.directory, self.base)

    def test_identity_binds_exact_private_inputs_to_the_base(self):
        original = self.load().identity
        self.assertEqual(original, "sha256:" + hashlib.sha256(self.manifest.read_bytes()).hexdigest())
        with self.assertRaisesRegex(ValueError, "manifest"):
            worker.PrivateTerminology(self.directory, b"different base")
        self.database.write_bytes(b"SQLite format 3\0replacement")
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.load()
        self.pin["loinc"]["sha256"] = hashlib.sha256(self.database.read_bytes()).hexdigest()
        self.assertNotEqual(original, self.load().identity)
        self.ucum.write_bytes(b"<different/>")
        self.pin["ucum"]["sha256"] = hashlib.sha256(self.ucum.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.load()

    def test_unchanged_manifest_refuses_every_changed_service_input(self):
        identity = self.load().identity
        manifest = self.manifest.read_bytes()
        for filename in sorted(self.pin["serviceInputs"]):
            with self.subTest(filename=filename):
                path = self.directory / filename
                original = path.read_bytes()
                path.write_bytes(original + b"\n")
                with self.assertRaisesRegex(ValueError, "service input checksum"):
                    worker.PrivateTerminology(self.directory, self.base)
                self.assertEqual(self.manifest.read_bytes(), manifest)
                path.write_bytes(original)
        config = self.directory / "service-config.json"
        config.write_bytes(b'{"service":"approved replacement"}')
        self.pin["serviceInputs"][config.name] = hashlib.sha256(config.read_bytes()).hexdigest()
        self.assertNotEqual(self.load().identity, identity)

    def test_rehashed_policy_with_wrong_default_still_refuses(self):
        path = self.directory / "default-edition-policy.json"
        path.write_bytes(path.read_bytes().replace(b"2.83", b"2.82"))
        self.pin["serviceInputs"][path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
        with self.assertRaisesRegex(ValueError, "default-edition policy"):
            self.load()

    def test_refuses_missing_data_wal_and_caller_selected_endpoint(self):
        sidecar = self.directory / "Loinc_2.83.db-wal"
        sidecar.touch()
        with self.assertRaisesRegex(ValueError, "standalone"):
            self.load()
        sidecar.unlink()
        self.pin["endpoint"] = "http://127.0.0.1:3001"
        with self.assertRaisesRegex(ValueError, "manifest"):
            self.load()
        del self.pin["endpoint"]
        self.database.unlink()
        with self.assertRaises(FileNotFoundError):
            self.load()

    def test_opt_in_refuses_before_opening_private_inputs_or_starting_java(self):
        self.manifest.write_text(json.dumps({"workerSHA256": hashlib.sha256(Path(worker.__file__).read_bytes()).hexdigest()}))
        with patch.dict(worker.os.environ, {"VALIDATOR_PRIVATE_TERMINOLOGY": "1"}), \
                patch.object(worker, "PrivateTerminology") as load, patch.object(worker.Engine, "start") as start:
            with self.assertRaisesRegex(ValueError, "requires Java isolation proof"):
                worker.Validator(self.directory)
        load.assert_not_called()
        start.assert_not_called()

    def test_readiness_requires_unversioned_witnesses_for_both_editions(self):
        terminology = self.load()
        replies = []
        for system, version, code in worker.TX_CONTROLS:
            replies.append({"resourceType": "Parameters", "parameter": [
                {"name": "system", "valueUri": system}, {"name": "version", "valueString": version},
                {"name": "code", "valueCode": code}, {"name": "result", "valueBoolean": True}
            ]})
        validator = object.__new__(worker.Validator)
        validator.terminology = terminology
        validator.engine = Mock(ready=True)
        with patch.object(worker.http.client, "HTTPConnection") as connect:
            connection = connect.return_value
            response = connection.getresponse.return_value
            response.status = 200
            response.read.side_effect = [json.dumps(reply).encode() for reply in replies]
            self.assertTrue(validator.healthy())
            self.assertEqual(connect.call_count, 2)
            connect.assert_called_with("127.0.0.1", 3000, timeout=2)
            for (args, kwargs), (system, _, code) in zip(connection.request.call_args_list, worker.TX_CONTROLS, strict=True):
                self.assertEqual(args, ("POST", "/tx/r4/CodeSystem/$validate-code"))
                self.assertEqual(json.loads(kwargs["body"])["parameter"], [
                    {"name": "url", "valueUri": system}, {"name": "code", "valueCode": code}])
            wrong = replies[1]
            wrong["parameter"][1]["valueString"] = "2013.10.21"
            response.read.side_effect = [json.dumps(reply).encode() for reply in replies]
            self.assertFalse(validator.healthy())
            response.status = 302
            self.assertFalse(validator.healthy())
            connection.getresponse.side_effect = OSError()
            self.assertFalse(validator.healthy())

    def test_both_java_modes_use_one_fixed_configuration(self):
        terminology = self.load()
        engine = worker.Engine(self.directory, {"guides": [{"file": "reviewed.tgz"}]}, self.directory, terminology)
        server = engine.command(("server", "8123"))
        pair = engine.command(("/fixtures/q.json", "/fixtures/r.json"), "/fixtures/output.json")
        self.assertEqual(server[:6], pair[:6])
        options = server[server.index("-version"):server.index("-ig")]
        self.assertEqual(pair[pair.index("-version"):pair.index("-output")], options)
        self.assertEqual(options, ["-version", "4.0.1", "-tx", "http://127.0.0.1:3000/tx/r4",
                                  "-fhir-settings", str(engine.settings), "-ecosystem", "n/a", "-disable-default-resource-fetcher"])
        self.assertEqual(json.loads(engine.settings.read_text()), {
            "ssrfProtectionEnabled": True,
            "ignoreDefaultPackageServers": True,
            "servers": [{"url": "http://127.0.0.1:3000/tx/r4", "type": "tx", "allowHttp": True, "allowPrivateNetwork": True}],
        })
        self.assertEqual(server[-2:], ["-ig", str(self.directory / "packages/reviewed.tgz")])
        self.assertEqual(pair[-2:], server[-2:])
        self.assertEqual(set(engine.child_environment()), {"PATH", "LANG"})
        legacy = worker.Engine(self.directory, engine.manifest, self.directory)
        for command in (server, pair, legacy.command(("server", "8123")), legacy.command(("/fixtures/q.json", "/fixtures/r.json"))):
            self.assertNotIn("-allow-example-urls", command)

    def test_service_loss_prevents_a_result_even_when_java_passes(self):
        validator = object.__new__(worker.Validator)
        validator.terminology = Mock()
        validator.terminology.require_ready.side_effect = [None, OSError("service stopped")]
        validator.engine = worker.Engine(self.directory, {"guides": []}, self.directory, validator.terminology)
        questionnaire, response = b'{"type":"synthetic-q"}', b'{"type":"synthetic-qr"}'

        def run(command, **kwargs):
            self.assertEqual(command[command.index("-tx") + 1], worker.TX_URL)
            self.assertEqual(set(kwargs["env"]), {"PATH", "LANG"})
            paths = list(map(Path, command[7:9]))
            self.assertEqual([path.read_bytes() for path in paths], [questionnaire, response])
            output = Path(command[command.index("-output") + 1])
            output.write_text(json.dumps({"resourceType": "Bundle", "entry": [
                {"resource": file_outcome(path)} for path in paths
            ]}))
            return SimpleNamespace(returncode=0)

        with patch.object(worker.subprocess, "run", side_effect=run) as java:
            with self.assertRaisesRegex(OSError, "service stopped"):
                validator.run_pair([questionnaire, response])
            java.assert_called_once()
            java.reset_mock()
            validator.terminology.require_ready.side_effect = OSError("service stopped")
            with self.assertRaisesRegex(OSError, "service stopped"):
                validator.run_pair([questionnaire, response])
            java.assert_not_called()

    def test_malformed_private_http_refuses_pair_and_leaves_engine_unready(self):
        validator = object.__new__(worker.Validator)
        validator.terminology = self.load()
        validator.identity = validator.terminology.identity
        validator.manifest = {"contractRevision": "pinned", "guides": []}
        validator.engine = worker.Engine(self.directory, validator.manifest, self.directory, validator.terminology)
        questionnaire = json.dumps({"resourceType": "Questionnaire", "meta": {"profile": [worker.QUESTIONNAIRE_PROFILE]}})
        response = json.dumps({"resourceType": "QuestionnaireResponse", "meta": {"profile": [worker.RESPONSE_PROFILE]}})
        raw = (worker.PAIR_PREFIX + questionnaire + worker.PAIR_INFIX + response + worker.PAIR_SUFFIX).encode()
        deliver = Mock()
        with patch.object(worker.http.client, "HTTPConnection") as connect, \
                patch.object(worker.subprocess, "run") as pair, patch.object(worker.subprocess, "Popen") as engine:
            connection = connect.return_value
            malformed_body = connection.getresponse.return_value
            malformed_body.status = 200
            malformed_body.read.side_effect = worker.http.client.IncompleteRead(b"synthetic private body")
            connection.getresponse.side_effect = [
                worker.http.client.BadStatusLine("synthetic private status line"), malformed_body
            ]
            validator.respond(worker.ROUTES[2], raw, deliver)
            self.assertEqual(connection.close.call_count, 1)
            self.assertEqual(connect.call_count, 1)
            pair.assert_not_called()
            engine.assert_not_called()
        deliver.assert_called_once_with(503, validator.report(raw, "questionnaire-response", "unavailable")[1])
        self.assertFalse(validator.healthy())

    def test_skipped_checks_and_transport_failures_are_unavailable(self):
        pair_only = official_issue("warning", "Questionnaire_QR_Q_NotFound", "QuestionnaireResponse")
        self.assertFalse(worker.private_checks_unavailable(outcome(pair_only), worker.PAIR_ONLY))
        self.assertTrue(worker.private_checks_unavailable(outcome(pair_only)))
        for text in ("Terminology server could not be reached", "Failed to connect to the terminology server"):
            finding = official_issue("information", "generic", "Questionnaire", text=text)
            self.assertTrue(worker.private_checks_unavailable(outcome(finding)))
        self.assertFalse(worker.private_checks_unavailable(outcome(
            official_issue("error", "unknown-code", "Questionnaire", text="Unknown code '999999-6' in http://loinc.org|2.83")
        )))


if __name__ == "__main__":
    unittest.main()
