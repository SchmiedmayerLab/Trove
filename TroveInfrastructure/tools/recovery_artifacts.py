# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Collect retained StoredArtifact evidence from a fenced recovered database.

The SQL callback must target the independently identified recovered database.
"""

from dataclasses import dataclass
import json
from pathlib import Path
import re
from uuid import UUID

from recovery_inventory import Refusal, _invalid_constant, _json_members, _require


MAX_SNAPSHOT_ROWS = 10_000
MAX_SNAPSHOT_BYTES = 9 * 1024**2  # SQL reserves 8 MiB for rows plus JSON envelope.
# Match ArtifactReference.Purpose and StoredArtifact.reference() in the server.
PURPOSES = {
    "consent": ("consents", "application/pdf", 10 * 1024**2),
    "publication": ("publications", "application/zip", 50 * 1024**2),
    "recording": ("recordings", "application/octet-stream", 2**31 - 1),
    "taskResponse": ("task-responses", "application/fhir+json", 16 * 1024**2),
}


@dataclass(frozen=True)
class Content:
    size: int
    sha256: str
    content_type: str


@dataclass(frozen=True)
class RetainedArtifact:
    logical_key: str
    owner: str
    content: Content


def _uuid(value):
    _require(type(value) is str, "Missing artifact ownership identity")
    try:
        identifier = UUID(value)
    except ValueError:
        raise Refusal("Invalid artifact ownership identity") from None
    _require(str(identifier) == value, "Noncanonical artifact ownership identity")
    return value


def collect(sql) -> tuple[RetainedArtifact, ...]:
    """Execute the single read-only snapshot query, then reconcile both directions.

    A callback error may carry `sqlstate`. The refusal names this code and no other error text.
    """
    try:
        raw = sql(Path(__file__).with_name("recovery_artifacts.sql").read_text())
    except Exception as error:
        state = getattr(error, "sqlstate", None)
        known = type(state) is str and re.fullmatch(r"[0-9A-Z]{5}", state) is not None
        raise Refusal("recovery_artifacts.sql could not complete, "
                      + (f"SQLSTATE {state}" if known else "SQLSTATE unknown")) from None
    try:
        _require(type(raw) is str and len(raw.encode("utf-8")) <= MAX_SNAPSHOT_BYTES,
                 "Recovered artifact snapshot exceeds byte limit")
        snapshot = json.loads(raw, object_pairs_hook=_json_members, parse_constant=_invalid_constant)
        return retained_closure(snapshot)
    except Refusal:
        raise
    except json.JSONDecodeError:
        raise Refusal("recovery_artifacts.sql returned invalid JSON") from None
    except Exception as error:
        raise Refusal(f"Unexpected recovered artifact snapshot shape, {type(error).__name__}") from None


def retained_closure(snapshot) -> tuple[RetainedArtifact, ...]:
    _require(snapshot != {"limit_exceeded": True}, "Recovered artifact snapshot exceeds SQL limits")
    _require(type(snapshot) is dict and set(snapshot) == {"registry", "references", "completed_exports"}
             and type(snapshot["registry"]) is list and type(snapshot["references"]) is list,
             "Incomplete recovered artifact snapshot")
    _require(len(snapshot["registry"]) <= MAX_SNAPSHOT_ROWS
             and len(snapshot["references"]) <= MAX_SNAPSHOT_ROWS, "Recovered artifact snapshot exceeds row limit")
    _require(type(snapshot["completed_exports"]) is int and snapshot["completed_exports"] == 0,
             "Completed study export closure is unsupported")
    registry = {}
    required = {}
    for row in snapshot["registry"]:
        identifier, owner = _uuid(row["id"]), _uuid(row["owner_id"])
        _require(identifier not in registry, "Duplicate artifact registry identity")
        purpose, state = row["purpose"], row["state"]
        _require(purpose in PURPOSES and state in ("staging", "ready", "retained", "discarding"),
                 "Unknown artifact purpose or state")
        directory, content_type, maximum = PURPOSES[purpose]
        study, group, participant, source = (row[name] for name in
            ("study_id", "group_id", "participant_id", "source_binding_id"))
        if purpose == "recording":
            _require(study is None and group is None and _uuid(participant) == owner,
                     "Invalid recording ownership")
            _uuid(source)
        else:
            _uuid(study)
            if group is not None:
                _uuid(group)
            _require(participant is None and source is None, "Invalid study artifact ownership")
        size, sha = row["byte_count"], row["digest"]
        _require(type(size) is int and 0 < size <= maximum and type(sha) is str
                 and re.fullmatch(r"(?!0{64})[0-9a-f]{64}", sha) is not None, "Invalid artifact content identity")
        content = Content(size, "sha256:" + sha, content_type)
        # Foundation UUID.uuidString uses uppercase. Object keys are case sensitive.
        key = f"artifacts/{directory}/{owner.upper()}/{identifier.upper()}"
        registry[identifier] = (row, RetainedArtifact(key, owner, content))
        if state == "retained":
            _require(row["cleanup_after"] is None and row["last_deleted_at"] is None,
                     "Retained artifact has discard evidence")
            required[identifier] = registry[identifier][1]

    referenced = set()
    for binding in snapshot["references"]:
        identifier = _uuid(binding["artifact_id"])
        _require(identifier in required and binding["valid"] is True,
                 "Dangling or non-retained accepted artifact reference")
        row, artifact = registry[identifier]
        _require(identifier not in referenced or row["purpose"] == "recording",
                 "Duplicate accepted non-recording artifact reference")
        _require(all(binding[name] == row[name] for name in
                     ("owner_id", "purpose", "study_id", "group_id", "participant_id", "source_binding_id", "digest")),
                 "Accepted artifact ownership or digest mismatch")
        _require(binding["key"] == (artifact.logical_key if row["purpose"] in ("consent", "publication") else None),
                 "Accepted artifact locator mismatch")
        expected_size = artifact.content.size if row["purpose"] == "recording" else None
        _require(binding["byte_count"] == expected_size, "Accepted artifact length mismatch")
        referenced.add(identifier)
    _require(referenced == set(required), "Retained artifact has no accepted owner reference")
    return tuple(sorted(required.values(), key=lambda artifact: artifact.logical_key))
