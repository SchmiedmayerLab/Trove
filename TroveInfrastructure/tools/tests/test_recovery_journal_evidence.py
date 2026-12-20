# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import base64
from dataclasses import asdict, replace
import hashlib
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_checkpoint as checkpoint  # noqa: E402
import recovery_inventory as inventory  # noqa: E402
import recovery_journal_evidence as evidence  # noqa: E402
import verify_aws_runtime_plan as runtime  # noqa: E402
from test_recovery_inventory import (ACCOUNT, ARN, REGION, object_entry, marker_entry,  # noqa: E402
                                     upload_entry, version_page, upload_page)
from test_verify_aws_runtime_plan import fenced_policy  # noqa: E402


BUCKET = "trove-dev-journal-fixture"
SCOPE = checkpoint.Scope("aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa", "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb")
PREFIX = f"recovery-journal/{SCOPE.environment}/{SCOPE.generation}/"
GENESIS = "sha256:" + "a" * 64
EPOCHS = (evidence.EpochStart(1, 1), evidence.EpochStart(3, 2), evidence.EpochStart(4, 2))


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def sha(raw):
    return "sha256:" + hashlib.sha256(raw).hexdigest()


class SyntheticJournal:
    def __init__(self):
        self.objects = {}
        self.streams = []
        self.requests = []
        self.version_reads = 0
        self.version_override = None
        self.second_listing = None
        self.uploads = []
        self.get_override = {}
        self.head_override = {}
        self.head_requests = []
        self.closed = False

    def pair(self, sequence, epoch, /, **changes):
        header = {"schemaVersion": 1, "sequence": sequence,
                  "binding": {"environmentID": SCOPE.environment.upper(), "datasetGeneration": SCOPE.generation.upper(),
                              "writerEpoch": epoch},
                  "operationID": f"00000000-0000-4000-8000-{sequence:012d}"}
        team = "CCCCCCCC-CCCC-4CCC-ACCC-CCCCCCCCCCCC"
        scopes = {"read": [], "write": [{"team": {"_0": team}}]}
        operation = {"action": "remove", "teamID": team, "membershipID": SCOPE.environment.upper(),
                     "principalID": SCOPE.generation.upper(), "predecessorRole": "researcher",
                     "predecessorVersion": 1, "invitationIDs": [], "grantIDs": []}
        reservation = encoded(header | {"scopes": scopes, "operation": operation,
                                        "scopeDigest": base64.b64encode(hashlib.sha256(encoded(scopes)).digest()).decode()})
        result = encoded(header | {"outcome": {"unchanged": {}},
                                  "reservationDigest": base64.b64encode(hashlib.sha256(reservation).digest()).decode()} | changes)
        self.objects[f"{PREFIX}reservations/{sequence}"] = reservation
        self.objects[f"{PREFIX}results/{sequence}"] = result
        return checkpoint.JournalReceipt(sequence, epoch, sha(reservation), sha(result))

    def rows(self):
        return [object_entry(key, f"version-{index}", size=len(raw))
                for index, (key, raw) in enumerate(sorted(self.objects.items()))]

    def aws(self, region, service, operation, request=None):
        if operation == "get-caller-identity":
            return {"Account": ACCOUNT, "Arn": ARN}
        assert request["Bucket"] == BUCKET and request["ExpectedBucketOwner"] == ACCOUNT
        if operation == "get-bucket-location":
            return {"LocationConstraint": REGION}
        if operation == "get-bucket-versioning":
            return {"Status": "Enabled"}
        assert request["Prefix"] == PREFIX and request["EncodingType"] == "url"
        if operation == "list-object-versions":
            self.version_reads += 1
            page = version_page(self.rows(), Name=BUCKET, Prefix=quote(PREFIX, safe=""))
            override = self.second_listing if self.version_reads > 1 and self.second_listing else self.version_override
            return page | (override or {})
        if operation == "list-multipart-uploads":
            return upload_page(self.uploads, Bucket=BUCKET, Prefix=quote(PREFIX, safe=""))
        raise AssertionError("Unexpected operation")

    def metadata(self, request):
        assert request["Bucket"] == BUCKET and request["ExpectedBucketOwner"] == ACCOUNT
        row = next(row for row in self.rows() if row["Key"] == quote(request["Key"], safe=""))
        assert request["VersionId"] == row["VersionId"]
        raw = self.objects[request["Key"]]
        return {"VersionId": row["VersionId"], "ContentLength": len(raw), "ServerSideEncryption": "AES256",
                "ETag": '"' + hashlib.md5(raw, usedforsecurity=False).hexdigest() + '"',
                "LastModified": inventory._timestamp(row["LastModified"]), "Metadata": {},
                "ResponseMetadata": {"HTTPStatusCode": 200}}

    def head_object(self, **request):
        self.head_requests.append(request)
        assert request["PartNumber"] == 1
        return self.metadata(request) | self.head_override

    def get_object(self, **request):
        self.requests.append(request)
        raw = self.objects[request["Key"]]
        body = self.get_override.get("Body")
        if body is None:
            body = BytesIO(raw)
        self.streams.append(body)
        return self.metadata(request) | {"Body": body} | self.get_override

    def close(self):
        self.closed = True


class JournalEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.world = SyntheticJournal()
        self.first = self.world.pair(1, 1)
        self.second = self.world.pair(2, 4)
        self.minimum = evidence.ScopedCheckpoint(SCOPE, 1, checkpoint.JournalCheckpoint(
            GENESIS, 1, 1, checkpoint.journal_receipt_digest(GENESIS, (self.first,)), 7))
        self.fence = {"bucket": BUCKET, "policy_sha256": "f" * 64, "configuration_absence": {}}
        self.target_patch = patch.object(inventory, "_target", return_value=inventory._Target("dev", ACCOUNT, REGION, BUCKET))
        self.target_patch.start()
        self.addCleanup(self.target_patch.stop)
        self.aws_patch = patch.object(inventory, "_aws", side_effect=self.world.aws)
        self.aws_patch.start()
        self.addCleanup(self.aws_patch.stop)
        self.fence_patch = patch.object(evidence, "live_journal_evidence", return_value=self.fence)
        self.verify_fence = self.fence_patch.start()
        self.addCleanup(self.fence_patch.stop)

    def collect(self, **changes):
        self.world.version_reads = 0
        parameters = dict(environment="dev", outputs={"recovery_journal_bucket": BUCKET}, expected_account=ACCOUNT,
                          scope=SCOPE, minimum=self.minimum, writer_epoch=4, epoch_starts=EPOCHS, client=self.world)
        return evidence.read_journal(**(parameters | changes))

    def refuse(self, **changes):
        with self.assertRaises(checkpoint.Refusal) as error:
            self.collect(**changes)
        self.assertEqual(str(error.exception), "Could not establish sealed journal version evidence")
        self.assertTrue(all(body.closed for body in self.world.streams))

    def test_exact_hashes_checkpoint_prefix_and_ordered_epochs(self):
        proof = self.collect()
        self.assertEqual(proof.receipts, (self.first, self.second))
        self.assertEqual(proof.reserved_through, 2)
        self.assertEqual(proof.writer_epoch, 4)
        self.assertEqual(len(self.world.requests), 4)
        self.assertEqual(self.world.head_requests, [request | {"PartNumber": 1} for request in self.world.requests])
        self.assertEqual([request["Key"] for request in self.world.requests],
                         [f"{PREFIX}{kind}/{number}" for number in (1, 2) for kind in ("reservations", "results")])
        self.assertTrue(all(body.closed for body in self.world.streams))
        self.assertEqual(self.verify_fence.call_count, 2)
        self.assertEqual(proof, self.collect())
        self.assertNotIn("version-", repr(proof))

    def test_existing_policy_verifier_rejects_open_fence_before_reading(self):
        # Exercise the real policy verifier with synthetic service responses.
        policy = fenced_policy("recovery_journal", BUCKET,
                               provisioning_role=f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deployer")
        outputs = {"account_id": ACCOUNT, "region": REGION, "recovery_journal_bucket": BUCKET,
                   "artifact_bucket": "trove-dev-artifacts-fixture", "backup_bucket": "trove-dev-backups-fixture"}
        self.verify_fence.side_effect = runtime.live_journal_evidence
        absence = {"get-bucket-lifecycle-configuration": "NoSuchLifecycleConfiguration",
                   "get-bucket-replication": "ReplicationConfigurationNotFoundError"}
        with patch.object(runtime, "journal_configuration_absence", return_value=absence), \
                patch.object(runtime, "command_json", side_effect=lambda _: {"Policy": json.dumps(policy)}):
            self.assertEqual(self.collect(outputs=outputs).receipts, (self.first, self.second))
            self.world.requests.clear()
            policy["Statement"] = [item for item in policy["Statement"] if item["Sid"] != "JournalWritesByActiveWriterOnly"]
            self.refuse(outputs=outputs)
            self.assertEqual(self.world.requests, [])

    def test_missing_pending_gaps_and_unknown_keys(self):
        original = self.world.objects.copy()
        for key in (f"{PREFIX}results/2", f"{PREFIX}reservations/1"):
            self.world.objects = original.copy()
            del self.world.objects[key]
            self.refuse()
        self.world.objects = {key: raw for key, raw in original.items() if key.endswith("/2")}
        self.refuse()
        self.world.objects = original | {PREFIX + "reservations/01": b"{}"}
        self.refuse()

    def test_null_old_delete_marker_and_foreign_version(self):
        rows = self.world.rows()
        for override in ({"Versions": [rows[0] | {"VersionId": "null"}, *rows[1:]]},
                         {"Versions": [rows[0], rows[0] | {"VersionId": "old", "IsLatest": False}, *rows[1:]]},
                         {"DeleteMarkers": [marker_entry(PREFIX + "other/1", "marker")]},
                         {"Versions": [object_entry("other/generation", "foreign")]},
                         {"Prefix": "other"}):
            self.world.version_override = override
            self.refuse()
        self.world.version_override = None
        self.world.uploads = [upload_entry(PREFIX + "results/3", "pending")]
        self.refuse()

    def test_result_binding_link_sequence_and_schema(self):
        for change in ({"reservationDigest": "different"}, {"operationID": SCOPE.environment}, {"sequence": 3},
                       {"schemaVersion": 2}, {"schemaVersion": True}, {"extra": "private"}, {"outcome": {"unknown": {}}},
                       {"binding": {"environmentID": SCOPE.generation, "datasetGeneration": SCOPE.generation,
                                    "writerEpoch": 4}}):
            self.world.pair(2, 4, **change)
            self.refuse()
        self.world.pair(2, 3)
        self.refuse()

    def test_duplicate_json_and_rewritten_checkpoint_prefix(self):
        key = PREFIX + "results/1"
        original = self.world.objects[key]
        self.world.objects[key] = original.replace(b'"schemaVersion":1', b'"schemaVersion":1,"schemaVersion":1')
        self.refuse()
        self.world.pair(1, 1, outcome={"rejected": {}})
        self.refuse()

    def test_checkpoint_and_epoch_truncation(self):
        self.refuse(minimum=replace(self.minimum, journal=replace(self.minimum.journal, receipt_digest=GENESIS)))
        self.refuse(epoch_starts=(evidence.EpochStart(1, 1), evidence.EpochStart(4, 4)))
        self.refuse(epoch_starts=(evidence.EpochStart(1, 1), evidence.EpochStart(4, 2), evidence.EpochStart(3, 2)))
        self.world.objects = {key: raw for key, raw in self.world.objects.items() if key.endswith("/1")}
        self.refuse(minimum=replace(self.minimum, journal=replace(self.minimum.journal, watermark=2, reserved_through=2)))

    def test_empty_checkpoint_independently_binds_generation_and_writer_epoch(self):
        self.world.objects.clear()
        empty = checkpoint.JournalCheckpoint(GENESIS, 0, 0, checkpoint.journal_receipt_digest(GENESIS, ()), 0)
        scoped = evidence.ScopedCheckpoint(SCOPE, 1, empty)
        epochs = (evidence.EpochStart(1, 1),)
        self.assertEqual(self.collect(minimum=scoped, writer_epoch=1, epoch_starts=epochs).reserved_through, 0)
        other = replace(SCOPE, generation="dddddddd-dddd-4ddd-addd-dddddddddddd")
        self.refuse(minimum=replace(scoped, scope=other), writer_epoch=1, epoch_starts=epochs)
        self.refuse(minimum=replace(scoped, writer_epoch=2), writer_epoch=1, epoch_starts=epochs)
        self.refuse(minimum=scoped, writer_epoch=2, epoch_starts=epochs)

    def test_completed_multipart_version_metadata_is_refused_even_for_one_part(self):
        self.assertEqual(self.world.uploads, [])
        for metadata in ({"PartsCount": 1}, {"PartsCount": 2}, {"ETag": '"' + "a" * 32 + '-1"'},
                         {"ChecksumType": "COMPOSITE"}, {"ETag": None}, {"ServerSideEncryption": "aws:kms"},
                         {"VersionId": "wrong"}):
            self.world.head_override = metadata
            self.refuse()
        self.world.head_override = {}
        for metadata in ({"PartsCount": 1}, {"ETag": '"' + "a" * 32 + '-1"'}, {"ChecksumType": "COMPOSITE"},
                         {"ETag": '"' + "a" * 32 + '"'}):
            self.world.get_override = metadata
            self.refuse()

    def test_withdrawn_outcome_preserves_raw_hashes_and_exact_link(self):
        reservation_key, result_key = PREFIX + "reservations/2", PREFIX + "results/2"
        reservation = json.loads(self.world.objects[reservation_key])
        team, study, participant, enrollment, principal = [f"00000000-0000-4000-8000-{n:012d}" for n in range(10, 15)]
        # Schema-one shapes from RecoveryWithdrawal and RecoveryWithdrawalEffect.
        reservation["operation"] = {"teamID": team, "studyID": study, "participantID": participant,
                                    "principalID": principal, "enrollmentID": enrollment, "createdAtMicroseconds": 100,
                                    "predecessorVersion": 1, "revision": 1, "adoptions": []}
        reservation["scopes"] = {"read": [{"team": {"_0": team}}, {"study": {"team": team, "study": study}}],
                                 "write": [{"enrollment": {"team": team, "study": study, "participant": participant,
                                                           "enrollment": enrollment}}]}
        reservation["scopeDigest"] = base64.b64encode(hashlib.sha256(encoded(reservation["scopes"])).digest()).decode()
        raw_reservation = encoded(reservation)
        result = json.loads(self.world.objects[result_key])
        result["outcome"] = {"withdrawn": {"_0": {"resultingVersion": 2, "effectiveAtMicroseconds": 200,
                                                 "auditID": principal, "taskClosureBase": 1}}}
        result["reservationDigest"] = base64.b64encode(hashlib.sha256(raw_reservation).digest()).decode()
        raw_result = encoded(result)
        self.world.objects[reservation_key] = raw_reservation
        self.world.objects[result_key] = raw_result
        receipt = checkpoint.JournalReceipt(2, 4, sha(raw_reservation), sha(raw_result))
        self.assertEqual(self.collect().receipts, (self.first, receipt))
        self.world.objects[result_key] = encoded(result | {"reservationDigest": "different"})
        self.refuse()

    def test_changed_inventory_fence_unknown_and_bounded_pagination(self):
        self.world.second_listing = {"Versions": self.world.rows()[:-1]}
        self.refuse()
        self.world.second_listing = None
        self.verify_fence.side_effect = [self.fence, self.fence | {"policy_sha256": "changed"}]
        self.refuse()
        self.verify_fence.side_effect = ValueError("private")
        self.refuse()
        self.verify_fence.side_effect = None
        self.world.version_override = {"IsTruncated": True, "NextKeyMarker": self.world.rows()[-1]["Key"],
                                       "NextVersionIdMarker": self.world.rows()[-1]["VersionId"]}
        with patch.object(evidence, "MAX_PAGES", 1):
            self.refuse()

    def test_scoped_pagination_preserves_exact_markers(self):
        rows = self.world.rows()
        first, second = rows[:2], rows[2:]
        cursor = (PREFIX + "reservations/2", first[-1]["VersionId"])
        pages = [version_page(first, next_marker=cursor, Name=BUCKET, Prefix=quote(PREFIX, safe="")),
                 version_page(second, request_marker=cursor, Name=BUCKET, Prefix=quote(PREFIX, safe=""))]
        target = inventory._Target("dev", ACCOUNT, REGION, BUCKET)
        with patch.object(inventory._Target, "s3", side_effect=pages) as request:
            versions = inventory._versions(target, prefix=PREFIX, max_pages=2, max_entries=4)
        self.assertEqual(len(versions), 4)
        self.assertEqual(request.call_args.kwargs["KeyMarker"], cursor[0])
        self.assertEqual(request.call_args.kwargs["VersionIdMarker"], cursor[1])
        self.assertEqual(request.call_args.kwargs["Prefix"], PREFIX)

    def test_raw_length_versions_and_bounds(self):
        for override in ({"VersionId": "other"}, {"ContentLength": 2}, {"LastModified": None}, {"DeleteMarker": True},
                         {"Body": BytesIO(b"")}, {"Body": BytesIO(b"x" * 4096)}):
            self.world.get_override = override
            # Overrides with a replacement stream are closed by the reader too.
            with self.assertRaises(checkpoint.Refusal):
                self.collect()
            if "Body" in override:
                self.assertTrue(override["Body"].closed)
        self.world.get_override = {}
        for limit, maximum in (("MAX_OBJECTS", 3), ("MAX_HISTORY_BYTES", 1), ("MAX_RECORD_BYTES", 1)):
            with patch.object(evidence, limit, maximum):
                self.refuse()


class OperatorEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.world = SyntheticJournal()
        self.receipt = self.world.pair(1, 1)
        minimum = evidence.ScopedCheckpoint(SCOPE, 1, checkpoint.JournalCheckpoint(
            GENESIS, 0, 0, checkpoint.journal_receipt_digest(GENESIS, ()), 0))
        self.authority = evidence.OperatorAuthority("dev", ACCOUNT, REGION, BUCKET, "fixture-lineage", 12, 14,
                                                    SCOPE, 1, minimum, (evidence.EpochStart(1, 1),))
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "authority.json"
        self.write_authority(self.authority)
        self.role = f"arn:aws:iam::{ACCOUNT}:role/trove-dev-deployer"
        self.policy = fenced_policy("recovery_journal", BUCKET, provisioning_role=self.role)
        self.outputs = {"account_id": ACCOUNT, "region": REGION, "recovery_journal_bucket": BUCKET,
                        "artifact_bucket": "trove-dev-artifacts-fixture", "backup_bucket": "trove-dev-backups-fixture",
                        "recovery_policy": {"mode": "bounded", "window_days": 14},
                        "runtime_enabled": False, "runtime_access_fenced": True}
        resources = {
            "aws_s3_bucket": {"id": BUCKET, "arn": f"arn:aws:s3:::{BUCKET}", "bucket_prefix": "trove-dev-journal-",
                              "force_destroy": False, "object_lock_enabled": False},
            "aws_s3_bucket_public_access_block": {"block_public_acls": True, "block_public_policy": True,
                                                  "ignore_public_acls": True, "restrict_public_buckets": True},
            "aws_s3_bucket_ownership_controls": {"rule": [{"object_ownership": "BucketOwnerEnforced"}]},
            "aws_s3_bucket_server_side_encryption_configuration": {
                "rule": [{"apply_server_side_encryption_by_default": [{"sse_algorithm": "AES256"}]}]},
            "aws_s3_bucket_versioning": {"versioning_configuration": [{"status": "Enabled"}]},
            "aws_s3_bucket_policy": {"policy": json.dumps(self.policy)},
        }
        self.state = {"version": 4, "lineage": self.authority.state_lineage, "serial": self.authority.state_serial,
                      "outputs": {name: {"value": value} for name, value in self.outputs.items()},
                      "resources": [{"mode": "managed", "type": kind, "name": "recovery_journal",
                                     "instances": [{"attributes": {"bucket": BUCKET} | values}]}
                                    for kind, values in resources.items()]}
        self.binding = {"identity": {"account": ACCOUNT, "region": REGION, "role": self.role},
                        "backend": {"key": "aws/terraform.tfstate", "workspace": "default"}}
        self.state_reads = 0
        self.change_state = False
        self.policy_reads = 0
        self.session = Mock()
        self.session.client.return_value = self.world
        self.session_factory = Mock(return_value=self.session)
        sdk = types.ModuleType("boto3")
        sdk.session = types.SimpleNamespace(Session=self.session_factory)
        sdk_config = types.ModuleType("botocore.config")
        self.config_factory = Mock(return_value=object())
        sdk_config.Config = self.config_factory
        sdk_core = types.ModuleType("botocore")
        sdk_core.config = sdk_config
        requirements = (Path(evidence.__file__).parents[1] / "validator/recovery-requirements.txt").read_text()
        versions = {line.split("==")[0]: line.split("==")[1].split()[0] for line in requirements.splitlines()
                    if line.startswith(("boto3==", "botocore=="))}
        env = {"TROVE_ENVIRONMENT": "dev", "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
               "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_PAGER": "",
               "AWS_ACCESS_KEY_ID": "synthetic-fixture", "AWS_SECRET_ACCESS_KEY": "synthetic-fixture",
               "AWS_SESSION_TOKEN": "synthetic-fixture"}
        for context in (patch.dict(os.environ, env, clear=True),
                        patch.dict(sys.modules, {"boto3": sdk, "botocore": sdk_core, "botocore.config": sdk_config}),
                        patch.object(evidence, "version", side_effect=versions.__getitem__),
                        patch.object(runtime, "operator_binding", return_value=self.binding),
                        patch.object(runtime, "command_json", side_effect=self.command_json),
                        patch.object(runtime, "journal_configuration_absence", return_value={
                            "get-bucket-lifecycle-configuration": "NoSuchLifecycleConfiguration",
                            "get-bucket-replication": "ReplicationConfigurationNotFoundError"}),
                        patch.object(inventory, "_aws", side_effect=self.world.aws)):
            context.start()
            self.addCleanup(context.stop)

    def write_authority(self, authority):
        raw = encoded({"format_version": 1} | asdict(authority))
        self.path.write_bytes(raw)
        self.path.chmod(0o600)
        self.digest = sha(raw)

    def command_json(self, command):
        if command[0] == "tofu":
            self.state_reads += 1
            assert command[-2:] == ["state", "pull"]
            if self.change_state and self.state_reads > 1:
                return self.state | {"serial": self.state["serial"] + 1}
            return self.state
        self.policy_reads += 1
        assert command[0] == "aws" and "get-bucket-policy" in command and BUCKET in command and ACCOUNT in command
        return {"Policy": json.dumps(self.policy)}

    def invoke(self, digest=None):
        output, errors = StringIO(), StringIO()
        with patch("sys.stdout", output), patch("sys.stderr", errors):
            status = evidence.main(["--environment", "dev", "--authority", str(self.path),
                                    "--authority-digest", self.digest if digest is None else digest])
        return status, output.getvalue(), errors.getvalue()

    def test_operator_pinned_scope_state_and_sdk_exact_requests(self):
        status, output, errors = self.invoke()
        self.assertEqual((status, errors), (0, ""))
        result = json.loads(output)
        self.assertEqual(set(result), {"evidence_digest", "receipt_digest"})
        self.assertEqual(result["receipt_digest"], checkpoint.journal_receipt_digest(GENESIS, (self.receipt,)))
        self.assertEqual((self.state_reads, self.policy_reads), (2, 2))
        self.session_factory.assert_called_once_with(aws_access_key_id="synthetic-fixture",
                                                     aws_secret_access_key="synthetic-fixture",
                                                     aws_session_token="synthetic-fixture", region_name=REGION)
        self.session.client.assert_called_once_with("s3", region_name=REGION, config=self.config_factory.return_value)
        self.assertTrue(self.config_factory.call_args.kwargs["ignore_configured_endpoint_urls"])
        self.assertTrue(self.world.closed)
        self.assertEqual(len(self.world.head_requests), 2)
        self.assertTrue(all(request["PartNumber"] == 1 for request in self.world.head_requests))
        self.assertTrue(all(value not in output for value in (BUCKET, ACCOUNT, PREFIX, "synthetic-fixture", "version-")))

    def test_operator_refuses_untrusted_input_or_wrong_scope_and_applied_configuration(self):
        self.assertEqual(self.invoke(digest=GENESIS)[0], 1)
        self.assertEqual(self.state_reads, 0)
        other = replace(SCOPE, generation="dddddddd-dddd-4ddd-addd-dddddddddddd")
        self.write_authority(replace(self.authority, scope=other))
        self.assertEqual(self.invoke()[0], 1)
        self.assertEqual(self.state_reads, 0)
        self.write_authority(self.authority)
        for name, value in (("runtime_access_fenced", False), ("recovery_journal_bucket", "wrong"),
                            ("recovery_policy", {"mode": "disposable", "window_days": None}),
                            ("recovery_journal_binding", {"environment_id": SCOPE.environment, "dataset_generation": other.generation})):
            original = self.state["outputs"].copy()
            self.state["outputs"][name] = {"value": value}
            status, output, errors = self.invoke()
            self.assertEqual((status, output), (1, ""))
            self.assertNotIn(BUCKET, errors)
            self.state["outputs"] = original
        self.session_factory.assert_not_called()

    def test_operator_refuses_unavailable_sdk_metadata_and_unpinned_sdk(self):
        with patch.object(evidence, "version", return_value="0.0.0"):
            status, output, errors = self.invoke()
        self.assertEqual((status, output), (1, ""))
        self.assertIn("pinned recovery SDK", errors)
        self.session_factory.assert_not_called()
        with patch.object(self.world, "head_object", side_effect=RuntimeError("private service error")):
            status, output, errors = self.invoke()
        self.assertEqual((status, output), (1, ""))
        self.assertIn("version metadata", errors)
        self.assertNotIn("private service error", errors)
        self.assertEqual(self.world.requests, [])
        self.assertTrue(self.world.closed)

    def test_operator_refuses_state_change_and_multipart(self):
        self.change_state = True
        status, output, _ = self.invoke()
        self.assertEqual((status, output), (1, ""))
        self.assertTrue(self.world.closed)
        self.change_state = False
        self.world.head_override = {"PartsCount": 1}
        status, output, _ = self.invoke()
        self.assertEqual((status, output), (1, ""))



if __name__ == "__main__":
    unittest.main()
