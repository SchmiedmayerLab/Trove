# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Read a sealed journal prefix under the existing provisioning-only journal fence."""

import argparse
import base64
from dataclasses import dataclass
import hashlib
from importlib.metadata import version
import json
import os
from pathlib import Path
import re
import sys
from uuid import UUID

sys.path.insert(0, str(Path(__file__).resolve().parent))
import recovery_checkpoint as checkpoint
import recovery_inventory as inventory
import verify_aws_runtime_plan as runtime
from verify_aws_runtime_plan import digest_json, live_journal_evidence


# Match RecoveryJournalLimits.standard and RecoveryJournalEncoding.maximumBytes.
MAX_OBJECTS = 100_000
MAX_PAGES = 2_000
MAX_HISTORY_BYTES = 64 * 1024 * 1024
MAX_RECORD_BYTES = 4 * 1024 * 1024
_REQUIRE = checkpoint._require


@dataclass(frozen=True)
class EpochStart:
    epoch: int
    first_sequence: int


@dataclass(frozen=True)
class ScopedCheckpoint:
    scope: checkpoint.Scope
    writer_epoch: int
    journal: checkpoint.JournalCheckpoint


@dataclass(frozen=True)
class JournalEvidence:
    scope: checkpoint.Scope
    writer_epoch: int
    genesis_digest: str
    receipts: tuple[checkpoint.JournalReceipt, ...]
    evidence_digest: str

    @property
    def reserved_through(self) -> int:
        return len(self.receipts)


@dataclass(frozen=True)
class _EvidenceBinding:
    environment: str
    account: str
    region: str
    scope: checkpoint.Scope
    minimum: ScopedCheckpoint
    writer_epoch: int
    epoch_starts: tuple[EpochStart, ...]
    receipts: tuple[checkpoint.JournalReceipt, ...]
    inventory_digest: str
    fence_digest: str


def _uuid(value):
    _REQUIRE(type(value) is str, "Invalid journal UUID")
    normalized = str(UUID(value))
    _REQUIRE(value.lower() == normalized, "Invalid journal UUID")
    return normalized


def _envelope(raw, scope, sequence, epoch, *, result):
    record = json.loads(raw.decode("utf-8"), object_pairs_hook=inventory._json_members,
                        parse_constant=inventory._invalid_constant)
    common = {"schemaVersion", "binding", "sequence", "operationID"}
    fields = {"reservationDigest", "outcome"} if result else {"scopes", "scopeDigest", "operation"}
    _REQUIRE(type(record) is dict and set(record) == common | fields, "Unknown journal envelope")
    checkpoint._integer(record["schemaVersion"], 1, 1)
    checkpoint._integer(record["sequence"], sequence, sequence)
    binding = record["binding"]
    _REQUIRE(type(binding) is dict and set(binding) == {"environmentID", "datasetGeneration", "writerEpoch"},
             "Unknown journal binding")
    checkpoint._integer(binding["writerEpoch"], epoch, epoch)
    _REQUIRE(_uuid(binding["environmentID"]) == scope.environment and
             _uuid(binding["datasetGeneration"]) == scope.generation, "Wrong journal scope")
    # Domain fields are decoded and canonically validated by native replay.
    if result:
        outcome = record["outcome"]
        _REQUIRE(type(outcome) is dict and len(outcome) == 1
                 and next(iter(outcome)) in ("rejected", "unchanged", "restricted", "withdrawn")
                 and type(next(iter(outcome.values()))) is dict, "Unknown journal outcome envelope")
    else:
        _REQUIRE(type(record["scopes"]) is dict and type(record["operation"]) is dict,
                 "Invalid journal domain envelope")
        scope_digest = record["scopeDigest"]
        _REQUIRE(type(scope_digest) is str and len(scope_digest) == 44, "Invalid journal scope digest encoding")
        decoded = base64.b64decode(scope_digest, validate=True)
        _REQUIRE(len(decoded) == 32 and base64.b64encode(decoded).decode("ascii") == scope_digest,
                 "Invalid journal scope digest encoding")
    return _uuid(record["operationID"]), record.get("reservationDigest")


def _version_metadata(response, row):
    _REQUIRE(response["VersionId"] == row.ref.version_id and type(response["ContentLength"]) is int
             and response["ContentLength"] == row.size and response["LastModified"] == row.last_modified
             and response.get("DeleteMarker", False) is False, "Journal version differs from listing")
    # HEAD with PartNumber requests the multipart count when applicable. The
    # ordinary SSE-S3 single PUT also has a quoted MD5 ETag (multipart has
    # a hyphenated ETag, even with one part). Refuse ambiguous metadata.
    etag = response.get("ETag")
    _REQUIRE(type(etag) is str and re.fullmatch(r'"[0-9a-f]{32}"', etag) is not None
             and response.get("ServerSideEncryption") == "AES256" and "PartsCount" not in response
             and response.get("ChecksumType", "FULL_OBJECT") == "FULL_OBJECT"
             and "SSECustomerAlgorithm" not in response and "SSEKMSKeyId" not in response,
             "Journal version lacks single PUT metadata")
    return etag


def _read(client, row, owner):
    request = dict(Bucket=row.ref.bucket, Key=row.ref.key, VersionId=row.ref.version_id, ExpectedBucketOwner=owner)
    etag = _version_metadata(client.head_object(**request, PartNumber=1), row)
    body = None
    try:
        response = client.get_object(**request)
        body = response["Body"]
        _REQUIRE(_version_metadata(response, row) == etag, "Journal HEAD and GET differ")
        raw = bytearray()
        while True:
            limit = min(65536, row.size - len(raw) + 1)
            chunk = body.read(limit)
            _REQUIRE(type(chunk) is bytes and len(chunk) <= limit, "Invalid journal stream chunk")
            if not chunk:
                break
            raw.extend(chunk)
            _REQUIRE(len(raw) <= row.size, "Journal version exceeds listed size")
        _REQUIRE(len(raw) == row.size, "Incomplete journal version")
        _REQUIRE(etag == '"' + hashlib.md5(raw, usedforsecurity=False).hexdigest() + '"',
                 "Journal single PUT ETag differs from raw bytes")
        return raw, hashlib.sha256(raw).digest()
    finally:
        if body is not None:
            body.close()


def _ordered_rows(versions, bucket, prefix):
    _REQUIRE(len(versions) <= MAX_OBJECTS, "Journal object limit exceeded")
    pairs = {}
    total = 0
    for row in versions:
        checkpoint._object_ref(row.ref)
        _REQUIRE(row.ref.bucket == bucket and row.ref.key.startswith(prefix) and row.latest is True
                 and row.delete_marker is False, "Journal has a foreign, noncurrent or deleted version")
        checkpoint._integer(row.size, 1, MAX_RECORD_BYTES)
        total += row.size
        _REQUIRE(total <= MAX_HISTORY_BYTES, "Journal byte limit exceeded")
        match = re.fullmatch(r"(reservations|results)/([1-9][0-9]{0,19})", row.ref.key[len(prefix):])
        _REQUIRE(match is not None, "Unknown journal key")
        kind, number = match.groups()
        sequence = int(number)
        checkpoint._integer(sequence, 1)
        pair = pairs.setdefault(sequence, {})
        _REQUIRE(kind not in pair, "Multiple versions of a journal key")
        pair[kind] = row
    for sequence, actual in enumerate(sorted(pairs), 1):
        _REQUIRE(sequence == actual and set(pairs[actual]) == {"reservations", "results"},
                 "Journal has a gap or pending reservation")
    return pairs


def _validate_authority(scope, minimum, writer_epoch, epoch_starts):
    checkpoint._record(minimum, ScopedCheckpoint)
    checkpoint._scope(minimum.scope, scope)
    minimum_epoch = minimum.writer_epoch
    minimum = minimum.journal
    checkpoint._record(minimum, checkpoint.JournalCheckpoint)
    checkpoint._digest(minimum.genesis_digest)
    checkpoint._digest(minimum.receipt_digest)
    checkpoint._integer(minimum.watermark, 0, MAX_OBJECTS // 2)
    checkpoint._integer(minimum.reserved_through, minimum.watermark, minimum.watermark)
    checkpoint._integer(minimum.realm_authority_revision)
    checkpoint._integer(minimum_epoch, 1)
    checkpoint._integer(writer_epoch, minimum_epoch)
    _REQUIRE(type(epoch_starts) is tuple and 0 < len(epoch_starts) <= MAX_OBJECTS,
             "Missing or oversized independent epoch authority")
    previous_epoch, previous_start = 0, 1
    checkpoint_start = None
    for start in epoch_starts:
        checkpoint._record(start, EpochStart)
        checkpoint._integer(start.epoch, previous_epoch + 1)
        checkpoint._integer(start.first_sequence, previous_start)
        if start.epoch == minimum_epoch:
            checkpoint_start = start.first_sequence
        if start.epoch > minimum_epoch:
            _REQUIRE(minimum.watermark < start.first_sequence, "Checkpoint crosses a later writer epoch")
        previous_epoch, previous_start = start.epoch, start.first_sequence
    _REQUIRE(epoch_starts[0].first_sequence == 1 and epoch_starts[-1].epoch == writer_epoch and checkpoint_start is not None
             and minimum.watermark >= checkpoint_start - 1, "Checkpoint disagrees with epoch authority")


def read_journal(*, environment, outputs, expected_account, scope, minimum, writer_epoch, epoch_starts, client,
                 expected_policy=None):
    """Collect exact version hashes, with a trusted scoped checkpoint and epoch authority.

    The caller supplies independently verified applied outputs, retained checkpoint
    and epoch starts, and a read-only S3 client from the isolated provisioning
    session while holding operator exclusion against changes to the fence. The
    existing live policy verifier must succeed before and after complete scoped
    listings and reads. No realm observation is produced here.
    """
    try:
        checkpoint._scope(scope, scope)
        _validate_authority(scope, minimum, writer_epoch, epoch_starts)
        journal = minimum.journal
        target = inventory._target(environment, outputs["recovery_journal_bucket"], expected_account, journal=True)
        identity = {"account": target.account, "region": target.region,
                    "role": f"arn:aws:iam::{target.account}:role/trove-{environment}-deployer"}
        prefix = f"recovery-journal/{scope.environment}/{scope.generation}/"

        def listing():
            versions = inventory._versions(target, prefix=prefix, max_pages=MAX_PAGES, max_entries=MAX_OBJECTS)
            uploads = inventory._uploads(target, prefix=prefix, max_pages=MAX_PAGES, max_entries=1)
            _REQUIRE(not uploads, "Journal has an incomplete multipart upload")
            return versions

        inventory._validate_target(target)
        fence = live_journal_evidence(outputs, identity, environment, expected=expected_policy)
        versions = listing()
        pairs = _ordered_rows(versions, target.bucket, prefix)
        _REQUIRE(len(pairs) >= max(journal.watermark, epoch_starts[-1].first_sequence - 1),
                 "Journal is shorter than independently established history")
        receipts = []
        operations = set()
        epoch_index = 0
        for sequence in range(1, len(pairs) + 1):
            while epoch_index + 1 < len(epoch_starts) and epoch_starts[epoch_index + 1].first_sequence <= sequence:
                epoch_index += 1
            epoch = epoch_starts[epoch_index].epoch
            pair = pairs[sequence]
            raw, reservation_hash = _read(client, pair["reservations"], target.account)
            operation, _ = _envelope(raw, scope, sequence, epoch, result=False)
            _REQUIRE(operation not in operations, "Repeated journal operation")
            operations.add(operation)
            raw, result_hash = _read(client, pair["results"], target.account)
            result_operation, link = _envelope(raw, scope, sequence, epoch, result=True)
            _REQUIRE(result_operation == operation and link == base64.b64encode(reservation_hash).decode("ascii"),
                     "Journal result does not bind the exact reservation")
            receipts.append(checkpoint.JournalReceipt(sequence, epoch, "sha256:" + reservation_hash.hex(),
                                                       "sha256:" + result_hash.hex()))
        receipts = tuple(receipts)
        _REQUIRE(checkpoint.journal_receipt_digest(journal.genesis_digest, receipts[:journal.watermark])
                 == journal.receipt_digest, "Journal checkpoint prefix differs")
        # Re-list first, then finish with a renewed closed policy observation.
        inventory._validate_target(target)
        _REQUIRE(listing() == versions, "Journal inventory changed")
        _REQUIRE(live_journal_evidence(outputs, identity, environment, expected=expected_policy) == fence, "Journal fence changed")
        evidence_digest = checkpoint.digest(_EvidenceBinding(environment, target.account, target.region, scope, minimum,
                                                             writer_epoch, epoch_starts, receipts,
                                                             checkpoint.digest(versions), "sha256:" + digest_json(fence)))
        return JournalEvidence(scope, writer_epoch, journal.genesis_digest, receipts, evidence_digest)
    except Exception:
        # SDK, CLI and decoding errors may contain private object data or identifiers.
        raise checkpoint.Refusal("Could not establish sealed journal version evidence") from None


@dataclass(frozen=True)
class OperatorAuthority:
    environment: str
    account: str
    region: str
    bucket: str
    state_lineage: str
    state_serial: int
    window_days: int
    scope: checkpoint.Scope
    writer_epoch: int
    minimum: ScopedCheckpoint
    epoch_starts: tuple[EpochStart, ...]


def _fields(record, names):
    _REQUIRE(type(record) is dict and set(record) == set(names.split()), "Invalid authority record fields")
    return record


def _authority(path, trusted_digest):
    checkpoint._digest(trusted_digest)
    runtime.private_file(path)
    with path.open("rb") as stream:
        raw = stream.read(MAX_RECORD_BYTES + 1)
    _REQUIRE(len(raw) <= MAX_RECORD_BYTES and "sha256:" + hashlib.sha256(raw).hexdigest() == trusted_digest,
             "Authority record differs from independently retained digest")
    value = _fields(json.loads(raw.decode("utf-8"), object_pairs_hook=inventory._json_members,
                               parse_constant=inventory._invalid_constant),
                    "format_version environment account region bucket state_lineage state_serial window_days "
                    "scope writer_epoch minimum epoch_starts")
    checkpoint._integer(value.pop("format_version"), 1, 1)
    value["scope"] = checkpoint.Scope(**_fields(value["scope"], "environment generation"))
    minimum = _fields(value["minimum"], "scope writer_epoch journal")
    minimum["scope"] = checkpoint.Scope(**_fields(minimum["scope"], "environment generation"))
    minimum["journal"] = checkpoint.JournalCheckpoint(**_fields(
        minimum["journal"], "genesis_digest watermark reserved_through receipt_digest realm_authority_revision"))
    value["minimum"] = ScopedCheckpoint(**minimum)
    _REQUIRE(type(value["epoch_starts"]) is list and 0 < len(value["epoch_starts"]) <= MAX_OBJECTS,
             "Invalid independent epoch starts")
    value["epoch_starts"] = tuple(EpochStart(**_fields(start, "epoch first_sequence")) for start in value["epoch_starts"])
    authority = OperatorAuthority(**value)
    checkpoint._scope(authority.scope, authority.scope)
    _validate_authority(authority.scope, authority.minimum, authority.writer_epoch, authority.epoch_starts)
    checkpoint._integer(authority.state_serial)
    checkpoint._text(authority.state_lineage)
    checkpoint._integer(authority.window_days, 1, 999999999)
    return authority


def _applied(directory, authority):
    binding = runtime.operator_binding(directory, authority.environment)
    identity, backend = binding["identity"], binding["backend"]
    _REQUIRE(identity["account"] == authority.account and identity["region"] == authority.region
             and backend["key"] == "aws/terraform.tfstate" and backend["workspace"] == "default",
             "Authority differs from canonical provisioning backend")
    state = runtime.command_json(["tofu", f"-chdir={directory}", "state", "pull"])
    _REQUIRE(type(state.get("version")) is int and state["version"] == 4
             and state.get("lineage") == authority.state_lineage and type(state.get("serial")) is int
             and state["serial"] == authority.state_serial, "Applied state differs from retained authority")
    outputs = {name: value["value"] for name, value in state["outputs"].items()}
    _REQUIRE(outputs.get("account_id") == authority.account and outputs.get("region") == authority.region
             and outputs.get("recovery_journal_bucket") == authority.bucket
             and outputs.get("runtime_access_fenced") is True and type(outputs.get("runtime_enabled")) is bool
             and checkpoint.RetentionPolicy.from_recovery_policy(outputs["recovery_policy"]).window_days == authority.window_days,
             "Applied journal configuration differs from retained authority")
    # The closed configuration does not expose a dataset binding. If a future
    # state does expose one, it must agree with the separately retained scope.
    if outputs.get("recovery_journal_binding") is not None:
        _REQUIRE(outputs["recovery_journal_binding"] == {"environment_id": authority.scope.environment,
                                                         "dataset_generation": authority.scope.generation},
                 "Applied journal binding differs from retained authority")
    runtime.applied_journal_identity(state, outputs)
    resources = {}
    for resource in state["resources"]:
        address = f'{resource["type"]}.{resource["name"]}'
        if resource["mode"] == "managed" and address in runtime.JOURNAL_INSTANCES:
            _REQUIRE(address not in resources and not resource.get("module") and len(resource["instances"]) == 1,
                     "Ambiguous applied journal configuration")
            instance = resource["instances"][0]
            _REQUIRE("index_key" not in instance and not instance.get("deposed") and instance.get("status") is None,
                     "Unknown applied journal instance")
            resources[address] = {"values": instance["attributes"]}
    runtime.verify_journal_settings(resources, authority.environment, existing=True)
    policy = json.loads(resources["aws_s3_bucket_policy.recovery_journal"]["values"]["policy"],
                        object_pairs_hook=inventory._json_members, parse_constant=inventory._invalid_constant)
    runtime.verify_fenced_document(policy, "recovery_journal", f"arn:aws:s3:::{authority.bucket}", identity["role"])
    return binding, outputs, policy


def _sdk_client(target):
    # Use only the same short-lived credentials and region as the verified
    # operator. Do not use a profile or a caller-supplied endpoint/client.
    requirements = (Path(__file__).resolve().parents[1] / "validator/recovery-requirements.txt").read_text()
    for name in ("boto3", "botocore"):
        pinned = re.search(rf"^{name}==([^ \n]+) ", requirements, re.MULTILINE)
        _REQUIRE(pinned is not None and version(name) == pinned[1], "Recovery SDK version differs from lock")
    import boto3
    from botocore.config import Config

    session = boto3.session.Session(aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
                                    aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"],
                                    aws_session_token=os.environ["AWS_SESSION_TOKEN"], region_name=target.region)
    config = Config(ignore_configured_endpoint_urls=True, connect_timeout=10, read_timeout=30,
                    retries={"total_max_attempts": 3, "mode": "standard"})
    return session.client("s3", region_name=target.region, config=config)


class OperatorRefusal(ValueError):
    """A safe description of the phase that could not be verified."""


def operator_evidence(authority_path, trusted_digest, environment):
    """Resolve canonical applied state and the independently pinned authority read-only."""
    import fcntl

    phase = "independently retained scope, checkpoint and epoch authority"
    try:
        authority = _authority(authority_path, trusted_digest)
        phase = "isolated provisioning session and operator exclusion"
        _REQUIRE(environment == authority.environment, "Wrong operator environment")
        target = inventory._target(environment, authority.bucket, authority.account, journal=True)
        _REQUIRE(target.region == authority.region, "Wrong operator region")
        _REQUIRE(not any(name.startswith(("TF_CLI_ARGS", "TOFU_CLI_ARGS", "TF_LOG", "TOFU_LOG"))
                         for name in os.environ), "Unexpected OpenTofu argument or logging overrides")
        directory = Path(__file__).resolve().parents[1] / "terraform/aws"
        descriptor = os.open(directory, os.O_RDONLY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            phase = "pinned applied backend, state and journal configuration"
            applied = _applied(directory, authority)
            _, outputs, policy = applied
            phase = "pinned recovery SDK and read-only client"
            client = _sdk_client(target)
            phase = "closed journal policy, version metadata, complete history and checkpoint prefix"
            try:
                proof = read_journal(environment=environment, outputs=outputs, expected_account=authority.account,
                                     scope=authority.scope, minimum=authority.minimum, writer_epoch=authority.writer_epoch,
                                     epoch_starts=authority.epoch_starts, client=client, expected_policy=(authority.bucket, policy))
            finally:
                client.close()
            phase = "unchanged applied backend, state and journal configuration"
            _REQUIRE(_applied(directory, authority) == applied, "Applied journal configuration changed during evidence read")
            return {"evidence_digest": "sha256:" + digest_json({"authority_digest": trusted_digest,
                                                                "journal_evidence_digest": proof.evidence_digest}),
                    "receipt_digest": checkpoint.journal_receipt_digest(proof.genesis_digest, proof.receipts)}
        finally:
            os.close(descriptor)
    except Exception:
        raise OperatorRefusal(f"Could not verify {phase}.") from None


def main(arguments=None):
    parser = inventory._ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--authority", required=True, type=Path)
    parser.add_argument("--authority-digest", required=True)
    options = parser.parse_args(arguments)
    try:
        summary = operator_evidence(options.authority, options.authority_digest, options.environment)
    except OperatorRefusal as error:
        print(f"Recovery journal evidence refused. {error}", file=sys.stderr)
        return 1
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
