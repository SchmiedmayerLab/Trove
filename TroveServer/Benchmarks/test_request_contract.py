"""The benchmarks' requests must match the served API; a changed contract otherwise breaks them unnoticed."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import sys
import tempfile
import types
import unittest
from unittest.mock import create_autospec, patch
from urllib.parse import parse_qs, urlsplit
import uuid

import yaml

import authenticated
import study_operations
from rekey_fixture import rekey
from test_frozen_export import frozen_archive
from test_rekey_fixture import recovery_fixture

ROOT = Path(__file__).resolve().parents[2]
API = "http://contract.test/api/v0"
RECORD = "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-exchange-entry-key"
TYPES = {"object": dict, "array": list, "string": str, "boolean": bool, "integer": int, "number": (int, float)}
SAMPLES = {"object": {}, "array": [], "string": "", "boolean": False, "integer": 0, "number": 0,
           "uuid": str(uuid.UUID(int=0)), "date-time": "2026-01-01T00:00:00.000Z"}


class ContractServer:
    """Answers the documented operations after checking each request against openapi.yaml."""

    def __init__(self):
        self.document = yaml.load((ROOT / "TroveAPI/openapi.yaml").read_bytes(), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        self.used = set()
        self.uploads = 0

    def resolve(self, value):
        while "$ref" in value:
            node = self.document
            for part in value["$ref"].removeprefix("#/").split("/"):
                node = node[part]
            value = node
        return value

    def operation(self, method, path):
        parts = path.strip("/").split("/")
        matches = [(sum(part.startswith("{") for part in template.strip("/").split("/")), template)
                   for template in self.document["paths"] if len(template.strip("/").split("/")) == len(parts)
                   and all(a == b or a.startswith("{") for a, b in zip(template.strip("/").split("/"), parts))]
        if not matches or method.lower() not in self.document["paths"][min(matches)[1]]:
            raise AssertionError(f"{method} {path} is not a documented operation")
        template = min(matches)[1]
        item = self.document["paths"][template]
        return template, item[method.lower()], item.get("parameters", []) + item[method.lower()].get("parameters", [])

    def check(self, schema, value, place, *, strict=False):
        """Refuses a value outside the schema. A strict check also refuses every name that the schema does not document."""
        schema = self.resolve(schema)
        kind = schema.get("type")
        if kind and (not isinstance(value, TYPES[kind]) or isinstance(value, bool) != (kind == "boolean")):
            raise AssertionError(f"{place}: {value!r} is not of type {kind}")
        if "enum" in schema and value not in schema["enum"]:
            raise AssertionError(f"{place}: {value!r} is not a documented value")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            raise AssertionError(f"{place}: {value!r} does not match {schema['pattern']}")
        if schema.get("format") == "uuid":
            try:
                uuid.UUID(value)
            except ValueError:
                raise AssertionError(f"{place}: {value!r} is not a UUID") from None
        if isinstance(value, list):
            for item in value:
                self.check(schema.get("items", {}), item, place, strict=strict)
        if not isinstance(value, dict):
            return
        properties = schema.get("properties", {})
        if missing := set(schema.get("required", [])) - set(value):
            raise AssertionError(f"{place}: missing {sorted(missing)}")
        closed = schema.get("additionalProperties") is False or (strict and properties)
        if closed and (unknown := set(value) - set(properties)):
            raise AssertionError(f"{place}: unknown {sorted(unknown)}")
        for name, child in value.items():
            if name in properties:
                self.check(properties[name], child, f"{place}.{name}", strict=strict)

    def complete(self, schema, value=None):
        """The given value with every required member it leaves out, as the smallest sample of its schema."""
        schema = self.resolve(schema)
        if isinstance(value, list):
            return [self.complete(schema.get("items", {}), item) for item in value]
        if schema.get("type") == "object" and (value is None or isinstance(value, dict)):
            properties, value = schema.get("properties", {}), value or {}
            return {**value, **{name: self.complete(properties[name], value.get(name))
                                for name in properties if name in value or name in schema.get("required", [])}}
        if value is not None:
            return value
        if "enum" in schema:
            return schema["enum"][0]
        if "pattern" in schema:
            return next(text for text in ("0" * 64, "A" * 43 + "=", "1", "US", "en") if re.search(schema["pattern"], text))
        return SAMPLES.get(schema.get("format"), SAMPLES.get(schema.get("type")))

    def request(self, url, method="GET", data=None, token=None, headers=None, expected=200, *, response_headers=None):
        address = urlsplit(url)
        path = address.path.removeprefix("/api/v0")
        template, operation, parameters = self.operation(method, path)
        name = f"{method} {template}"
        self.used.add(name)
        query = parse_qs(address.query)
        parameters = [self.resolve(parameter) for parameter in parameters]
        if unknown := set(query) - {item["name"] for item in parameters if item["in"] == "query"}:
            raise AssertionError(f"{name}: unknown query {sorted(unknown)}")
        sent = {key.lower() for key in headers or {}}
        if missing := [item["name"] for item in parameters if item["in"] == "header" and item.get("required") and item["name"].lower() not in sent]:
            raise AssertionError(f"{name}: missing headers {missing}")
        body = self.resolve(operation.get("requestBody", {}))
        if data is None and body.get("required"):
            raise AssertionError(f"{name}: missing body")
        if isinstance(data, dict):
            self.check(body["content"]["application/json"]["schema"], data, name)
        # The default response documents problems only.
        response = operation["responses"].get(str(expected), operation["responses"].get("default") if expected >= 400 else None)
        if response is None:
            raise AssertionError(f"{name}: undocumented response {expected}")
        [(_, documented)] = self.resolve(response)["content"].items()
        value = ({"title": "Refused", "status": expected} if expected >= 400
                 else self.answer(name, data, path.strip("/").split("/"), query))
        if isinstance(value, bytes):
            return value
        value = self.complete(documented["schema"], value)
        self.check(documented["schema"], value, f"{name} {expected}", strict=True)
        return json.dumps(value).encode()

    def answer(self, name, data, path, query):
        identifier = str(uuid.uuid4())
        text = "Consent"
        export = {"id": path[3] if len(path) > 3 else identifier, "studyId": path[1] if len(path) > 1 else identifier,
                  "status": "ready", "outputCount": 0, "recordCount": 0}
        content = frozen_archive({"id": export["id"], "studyId": export["studyId"]})
        export.update(byteCount=len(content), sha256=hashlib.sha256(content).hexdigest())
        source = {**recovery_fixture()["registration"]["source"], "id": identifier, "repositoryKind": "healthkit"}
        if name == "POST /participant/sources":
            self.registration = {"source": source, "installation": {"registrationID": data["registrationID"], "sourceID": identifier}}
        answers = {
            "GET /groups": [{"id": identifier}],
            "POST /groups/{groupId}/studies": {"id": identifier, "draftRevision": identifier},
            "PATCH /studies/{studyId}": {"id": path[1] if len(path) > 1 else "", "draftRevision": identifier},
            "GET /participant/enrollments/{enrollmentId}/consent-presentation": {
                "markdown": text, "presentation": {"digest": hashlib.sha256(text.encode()).hexdigest()}, "enrollmentETag": '"1"'},
            "POST /participant/enrollments/{enrollmentId}/consents": {
                "id": identifier, "presentation": {"digest": hashlib.sha256(text.encode()).hexdigest()}},
            "POST /participant/sources": getattr(self, "registration", None),
            "POST /participant/source-installations/{registrationId}/identity": {
                **recovery_fixture(), "registration": getattr(self, "registration", None)},
            "GET /studies/{studyId}/participants": {
                "items": [{"enrollmentId": str(uuid.UUID(int=index))} for index in ([25] if "after" in query else range(25))],
                **({} if "after" in query else {"nextAfter": str(uuid.UUID(int=24))})},
            "GET /studies/{studyId}/data": {"records": []},
            "GET /studies/{studyId}/exports/{exportId}/records": {"exportId": export["id"], "members": []},
            "GET /studies/{studyId}/exports/{exportId}/download": content,
        }
        if name.startswith("POST /studies/{studyId}/exports"):
            return export
        if name == "POST /participant/sources/{sourceId}/events":
            return self.receipt(data, path[2])
        if name == "POST /participant/sources/{sourceId}/events/batch":
            return [self.receipt(submission, path[2]) for submission in data["events"]]
        return answers.get(name, {"id": identifier})

    def receipt(self, submission, source):
        self.uploads += 1
        event = base64.b64decode(submission["eventBase64"])
        return {"eventId": str(uuid.uuid4()), "sourceId": source, "producerEventIdentifier": authenticated.record_version_identifier(event),
                "payloadSHA256": hashlib.sha256(event).hexdigest(), "nodeCount": len(json.loads(event)["entry"]),
                "targetIntentSHA256": hashlib.sha256(authenticated.canonical_targets(submission["targets"])).hexdigest()}


def keyed(bundle, **arguments):
    """Stands in for the guide's identity functions, which this test does not need."""
    identifier = {"system": "urn:record-version", "value": arguments["native_record_id"]}
    for entry in bundle["entry"]:
        if entry["resource"]["resourceType"] == "Provenance":
            entry["extension"] = [{"url": RECORD, "valueIdentifier": identifier}]
    return bundle


class RequestContractTests(unittest.TestCase):
    def setUp(self):
        self.server = ContractServer()
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.stack = object.__new__(study_operations.OperationsCheckpoint)
        self.stack.args = argparse.Namespace(participants=26, events=2, batch_size=1, assets=Path(directory.name))
        self.stack.api, self.stack.evidence = API, Path(directory.name)
        self.stack.token = lambda username: username
        self.stack.publish_draft = lambda *_: None
        self.stack.sql = lambda _: ""
        canonical = types.SimpleNamespace(loads_lossless=json.loads, canonical_bytes=lambda value: json.dumps(value).encode())
        for replaced in (
            patch("verify_process_restart.request", self.server.request),
            patch.object(authenticated, "request", self.server.request),
            patch.object(study_operations, "request", self.server.request),
            patch.object(authenticated, "rekey", create_autospec(rekey, side_effect=keyed)),
            patch.dict(sys.modules, {"Scripts": types.ModuleType("Scripts"), "Scripts.canonical_json": canonical}),
            patch.object(sys, "path", list(sys.path)),
        ):
            replaced.start()
            self.addCleanup(replaced.stop)

    def test_setup_and_uploads_follow_the_contract(self):
        researcher, _, _, workloads = authenticated.prepare_workload(self.stack)
        self.assertEqual(len(workloads), 26)
        for batch_size in (1, 2):
            self.stack.args.batch_size = batch_size
            authenticated.check_upload_authority(self.stack, workloads, researcher)
            for workload in workloads:
                authenticated.upload(self.stack, workload, range(batch_size))
        self.assertEqual(self.server.uploads, 3 * len(workloads))
        self.assertNotIn("identityKeyBase64", (self.stack.evidence / "workload.json").read_text())
        self.assertNotIn("Trove-Source-Credential", (self.stack.evidence / "workload.json").read_text())

    def test_reads_and_refused_exports_follow_the_contract(self):
        study = str(uuid.uuid4())
        self.assertEqual(study_operations.read_study(self.stack, "reader", study, study_operations.Measurements()), (0, 0))
        study_operations.check_page_limits(self.stack, "reader", study)
        refused = study_operations.RefusedExports(self.stack, "reader", study, ["researcher", "participant"])
        refused.attempt()
        self.assertEqual(refused.verify(), {"rounds": 1, "deniedRequests": 6, "auditFailures": 3})

    def test_a_request_outside_the_contract_fails(self):
        source = {"registrationID": str(uuid.uuid4()), "repositoryKind": "healthkit", "credentialBase64": "A" * 43 + "="}
        self.server.request(API + "/participant/sources", "POST", source)
        for changed in ({"repositoryKind": None}, {"extra": 1}, {"repositoryKind": "unknown"}, {"registrationID": "1"}, {"credentialBase64": 5}):
            body = {name: value for name, value in {**source, **changed}.items() if value is not None}
            with self.subTest(body=body), self.assertRaises(AssertionError):
                self.server.request(API + "/participant/sources", "POST", body)
        for url, method in (("/participant/sources/1/events", "POST"), ("/studies/1/data?page=2", "GET"), ("/studies/1/data", "POST")):
            with self.subTest(url=url), self.assertRaises(AssertionError):
                self.server.request(API + url, method, {"eventBase64": "", "targets": []} if method == "POST" else None)

    def test_a_response_outside_the_contract_fails(self):
        for answer in ({"items": [], "next": None}, {"items": [{"enrollmentId": 1}]}):
            with (self.subTest(answer=answer), patch.object(self.server, "answer", return_value=answer), self.assertRaises(AssertionError)):
                self.server.request(API + "/studies/1/participants")
        with self.assertRaises(AssertionError):
            self.server.request(API + "/studies/1/participants", expected=201)


if __name__ == "__main__":
    unittest.main()
