# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Normalize one physical Barman Cloud archive from trusted offline observations.

Trove pins PostgreSQL 18.7, CNPG 1.30.1, plugin 0.16.0 and gzip data/WAL compression. The
plugin's containers/sidecar-requirements.in pins Barman 3.20.1. See that Barman
release's src/barman/{cloud,infofile,xlog}.py and clients/cloud_walarchive.py.
The direct cloud uploader uses server_name=cloud inside backup.info, independently
of the archive name. DONE follows upload finalization, but the catalog does not
record the exact count or checksums of split tar files.

The caller must establish the archive-to-generation binding for all versions,
including older versions and markers, exhaustive version
listing under exclusion and exact version readback (raw byte SHA-256, metadata
and length). Physical verification is an additional input: a base requires an
independently established complete payload set, verified tar content, backup
label and control data; WAL requires verified decompression and long page header.
This adapter parses only bounded control files and does not perform those heavy
checks. It refuses child WAL segments containing a mid-segment timeline fork
until the reader can verify the transition and preceding bytes. It selects
current versions and accounts for older versions of those
keys; a historical selection hidden by a marker requires a different adapter.
Ancillary partial WAL and backup-history files are returned separately for
residual accounting. They cannot satisfy the planner's WAL or base requirements.
A result alone cannot establish a complete pruning inventory or a restore point.
"""

from __future__ import annotations

from bisect import bisect_left, bisect_right
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import gzip
import hashlib
from io import BytesIO
import re
import struct
from typing import BinaryIO, Literal
import zlib

import recovery_checkpoint as checkpoint
from recovery_inventory import VersionObservation


MAX_VERSIONS = 100_000
MAX_CONTROL_BYTES = 1024 * 1024
MAX_HISTORY_BYTES = 64 * 1024
STREAM_CHUNK_BYTES = 64 * 1024
# PostgreSQL 18 xlog_internal.h, on the supported 64-bit little-endian
# Linux targets. The four pad bytes align xlp_sysid to an eight-byte boundary.
WAL_LONG_HEADER = struct.Struct("<HHIQI4xQII")
WAL_MAGIC = 0xD118
WAL_LONG_HEADER_FLAG = 0x0002
WAL_HEADER_FLAGS = 0x000F
WAL_BLOCK_BYTES = 8192

# Barman 3.20.1 infofile.BackupInfo Field descriptors serialized by
# FieldListFile.save(). Other attributes such as backup_id are not fields.
BACKUP_INFO_FIELDS = frozenset({
    "backup_label", "backup_name", "begin_offset", "begin_time", "begin_wal", "begin_xlog",
    "children_backup_ids", "cluster_size", "compression", "config_file", "copy_stats", "data_checksums",
    "deduplicated_size", "encryption", "end_offset", "end_time", "end_wal", "end_xlog", "error",
    "hba_file", "ident_file", "included_files", "mode", "parent_backup_id", "pgdata", "server_name",
    "size", "snapshots_info", "status", "summarize_wal", "systemid", "tablespaces", "timeline", "version",
    "xlog_segment_size",
})
# BackupInfo._hide_if_null contains exactly these two fields in 3.20.1.
REQUIRED_BACKUP_INFO_FIELDS = BACKUP_INFO_FIELDS - {"backup_name", "snapshots_info"}


@dataclass(frozen=True)
class ArchiveBinding:
    scope: checkpoint.Scope
    database: Literal["trove", "keycloak"]
    bucket: str
    prefix: str  # Exact key prefix including the server name and trailing slash.
    server_name: str
    system_identifier: int
    wal_segment_size: int
    postgres_version: int  # PostgreSQL server_version_num.


@dataclass(frozen=True)
class Readback:
    listing: VersionObservation
    content: checkpoint.Content | None
    # Raw object bytes only for current backup.info and timeline histories.
    body: bytes | None = None


@dataclass(frozen=True)
class VerifiedVersion:
    ref: checkpoint.ObjectRef
    sha256: str  # SHA-256 of the stored bytes, including compression.


@dataclass(frozen=True)
class BaseVerification:
    """Independent physical evidence for this exact completed upload.

    Members must be the independently verified complete set (including the
    final backup.info), with all payload parts read and validated. Discovering
    contiguous names in the same listing cannot establish the final part count.
    System identifier, WAL size and backup_label come from the verified payload.
    PostgreSQL server_version_num and end_lsn come from independent source and
    completion evidence for the same backup. A successful catalog status or tar
    listing is insufficient to produce this evidence.
    """

    info: checkpoint.ObjectRef
    members: tuple[VerifiedVersion, ...]
    system_identifier: int
    wal_segment_size: int
    postgres_version: int
    backup_label: str
    end_lsn: int


@dataclass(frozen=True)
class WalVerification:
    """Reader evidence from a complete, validated uncompressed WAL segment.

    The reader validates the compression stream and PostgreSQL long-page-header
    format (including magic and layout) and measures the entire decoded length.
    Header fields are from the decoded bytes; version.sha256 binds those bytes
    to the exact stored object that was read.
    """

    version: VerifiedVersion
    decoded_size: int
    system_identifier: int
    segment_size: int
    page_address: int
    header_timeline: int


@dataclass(frozen=True)
class ArchiveObservation:
    binding: ArchiveBinding  # Independently observed archive ownership/lineage.
    observed_at: datetime
    complete: bool  # All pages and versions for this exact prefix, under exclusion.
    active: bool
    objects: tuple[Readback, ...]
    bases: tuple[BaseVerification, ...]
    wal: tuple[WalVerification, ...]


@dataclass(frozen=True)
class Catalog:
    archive: checkpoint.Archive
    objects: tuple[checkpoint.ObjectVersion, ...]
    # Known ancillary Barman objects, including their markers and old versions.
    # Do not omit them from whole-bucket accounting or assume them deletable.
    auxiliary: tuple[VersionObservation, ...]


_require = checkpoint._require


def _number(value: str) -> int:
    _require(re.fullmatch(r"[0-9]{1,20}", value) is not None, "Invalid catalog integer")
    return int(value)


def _lsn(value: str) -> int:
    _require(re.fullmatch(r"[0-9A-Fa-f]{1,8}/[0-9A-Fa-f]{1,8}", value) is not None, "Invalid catalog LSN")
    high, low = value.split("/")
    return (int(high, 16) << 32) | int(low, 16)


def _wal_position(name: str, size: int) -> tuple[int, int]:
    _require(re.fullmatch(r"[0-9A-F]{24}", name) is not None, "Invalid WAL segment name")
    timeline, log, segment = (int(name[index:index + 8], 16) for index in (0, 8, 16))
    per_log = (1 << 32) // size
    _require(timeline > 0 and segment < per_log, "Invalid WAL segment geometry")
    return timeline, log * per_log + segment


def _timestamp(value: str) -> datetime:
    _require(re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}"
                          r"(?:\.[0-9]{1,6})?[+-][0-9]{2}:[0-9]{2}", value) is not None,
             "Catalog timestamp requires an explicit timezone")
    try:
        return datetime.fromisoformat(value).astimezone(timezone.utc)
    except (ValueError, OverflowError):
        raise checkpoint.Refusal("Invalid catalog timestamp") from None


def _body(readback: Readback, limit: int, *, compressed: bool = False) -> str:
    raw = readback.body
    content = readback.content
    _require(type(raw) is bytes and 0 < len(raw) <= limit and len(raw) == content.size
             and "sha256:" + hashlib.sha256(raw).hexdigest() == content.sha256,
             "Missing, oversized or mismatched control-file bytes")
    try:
        if compressed:
            with gzip.GzipFile(fileobj=BytesIO(raw)) as stream:
                raw = stream.read(limit + 1)
        _require(0 < len(raw) <= limit, "Oversized or empty decoded control file")
        return raw.decode("utf-8")
    except (OSError, EOFError, UnicodeError, zlib.error):
        raise checkpoint.Refusal("Invalid control-file encoding") from None


def _info(readback: Readback) -> dict[str, str]:
    fields = {}
    for line in _body(readback, MAX_CONTROL_BYTES).split("\n"):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        name, separator, value = line.partition("=")
        name = name.strip()
        _require(separator == "=" and name in BACKUP_INFO_FIELDS and name not in fields,
                 "Invalid, unsupported or duplicate backup.info field")
        fields[name] = value.strip()
    _require(REQUIRED_BACKUP_INFO_FIELDS <= fields.keys(), "Missing required backup.info field")
    return fields


def _history(readback: Readback, timeline: int, compressed: bool) -> tuple[tuple[int, int], ...]:
    result = []
    for line in _body(readback, MAX_HISTORY_BYTES, compressed=compressed).split("\n"):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.strip().split("\t")
        _require(len(parts) == 3 and bool(parts[2].strip()), "Malformed timeline history")
        parent, fork = _number(parts[0]), _lsn(parts[1])
        _require(0 < parent < timeline and fork > 0
                 and (not result or (parent > result[-1][0] and fork > result[-1][1])),
                 "Invalid timeline ancestry")
        result.append((parent, fork))
    _require(bool(result) and result[0][0] == 1, "Timeline history lacks its root")
    return tuple(result)


def _classify(relative: str, size: int) -> tuple[str, str | int | tuple[int, int], bool]:
    """Classify exact Barman paths, without normalizing object keys."""
    base = re.fullmatch(r"base/([0-9]{8}T[0-9]{6})/(backup\.info|data(?:_[0-9]{4,})?\.tar\.gz)", relative)
    if base:
        try:
            datetime.strptime(base[1], "%Y%m%dT%H%M%S")
        except ValueError:
            raise checkpoint.Refusal("Invalid Barman backup ID") from None
        return "base", base[1], False
    history = re.fullmatch(r"wals/([0-9A-F]{8})\.history(\.gz)?", relative)
    if history:
        timeline = int(history[1], 16)
        _require(timeline > 1, "Invalid history timeline")
        return "history", timeline, bool(history[2])
    wal = re.fullmatch(r"wals/([0-9A-F]{16})/([0-9A-F]{24})(\.partial|\.[0-9A-F]{8}\.backup)?(\.gz)?", relative)
    _require(wal is not None and wal[1] == wal[2][:16], "Unknown or misplaced Barman archive object")
    position = _wal_position(wal[2], size)
    return ("auxiliary" if wal[3] else "wal"), position, bool(wal[4])


def _verified_version(version: VerifiedVersion, readback: Readback) -> None:
    checkpoint._record(version, VerifiedVersion)
    _require(version.ref == readback.listing.ref and version.sha256 == readback.content.sha256,
             "Physical evidence refers to a different object version or checksum")


def verify_wal_stream(binding: ArchiveBinding, readback: Readback, stream: BinaryIO) -> WalVerification:
    """Validate a complete archived segment without retaining its payload.

    The caller must open the exact immutable object version from the readback.
    Compare the entire stored stream to its observed length and digest, validate
    the gzip stream if present, and inspect the decoded long page header. This
    does not replace PostgreSQL replay or prove record-level WAL consistency.
    """
    checkpoint._record(binding, ArchiveBinding)
    checkpoint._record(readback, Readback)
    checkpoint._record(readback.listing, VersionObservation)
    checkpoint._object_ref(readback.listing.ref)
    checkpoint._content(readback.content)
    checkpoint._integer(binding.postgres_version, 180007, 180007)
    checkpoint._integer(binding.system_identifier, 1)
    size = binding.wal_segment_size
    checkpoint._integer(size, 2**20, 2**30)
    _require(size & (size - 1) == 0, "Invalid archive WAL geometry")
    checkpoint._integer(readback.listing.size, 1)
    ref = readback.listing.ref
    content = readback.content
    _require(readback.listing.latest is True and readback.listing.delete_marker is False
             and ref.bucket == binding.bucket and binding.prefix == f"databases/{binding.server_name}/"
             and ref.key.startswith(binding.prefix) and readback.listing.size == content.size,
             "WAL readback does not match a current version in the expected archive")
    kind, position, compressed = _classify(ref.key[len(binding.prefix):], size)
    _require(kind == "wal" and isinstance(position, tuple), "WAL reader requires a full archived segment")
    timeline, number = position
    _require((compressed and content.size <= 2 * size + STREAM_CHUNK_BYTES)
             or (not compressed and content.size == size), "Invalid stored WAL length")

    header = bytearray()
    stored = decoded = 0
    sha = hashlib.sha256()
    decoder = zlib.decompressobj(16 + zlib.MAX_WBITS) if compressed else None

    def consume(data: bytes) -> None:
        nonlocal decoded
        decoded += len(data)
        _require(decoded <= size, "Decoded WAL exceeds segment length")
        header.extend(data[:WAL_LONG_HEADER.size - len(header)])

    try:
        while True:
            chunk = stream.read(STREAM_CHUNK_BYTES)
            _require(type(chunk) is bytes and len(chunk) <= STREAM_CHUNK_BYTES, "Invalid WAL stream read")
            if not chunk:
                break
            stored += len(chunk)
            _require(stored <= content.size, "Stored WAL exceeds observed length")
            sha.update(chunk)
            if decoder is None:
                consume(chunk)
                continue
            while chunk:
                _require(not decoder.eof, "Trailing data after compressed WAL segment")
                output = decoder.decompress(chunk, STREAM_CHUNK_BYTES)
                _require(not decoder.unused_data, "Trailing data after compressed WAL segment")
                tail = decoder.unconsumed_tail
                _require(bool(output) or len(tail) < len(chunk), "Compressed WAL decoder did not advance")
                consume(output)
                chunk = tail
        _require(decoder is None or decoder.eof, "Incomplete compressed WAL segment")
    except (OSError, EOFError, zlib.error):
        raise checkpoint.Refusal("Could not validate archived WAL stream") from None

    observed_sha = "sha256:" + sha.hexdigest()
    _require(stored == content.size and observed_sha == content.sha256,
             "Stored WAL length or checksum differs from readback")
    _require(decoded == size and len(header) == WAL_LONG_HEADER.size, "Incomplete decoded WAL segment")
    magic, flags, header_timeline, address, _, system_identifier, segment_size, block_size = WAL_LONG_HEADER.unpack(header)
    _require(magic == WAL_MAGIC and flags & WAL_LONG_HEADER_FLAG != 0 and flags & ~WAL_HEADER_FLAGS == 0
             and block_size == WAL_BLOCK_BYTES, "Invalid PostgreSQL 18 WAL long page header")
    _require((system_identifier, segment_size, address, header_timeline)
             == (binding.system_identifier, size, number * size, timeline), "WAL long header differs from archive binding")
    return WalVerification(VerifiedVersion(ref, observed_sha), decoded, system_identifier, segment_size, address, header_timeline)


def _base(binding: ArchiveBinding, base_id: str, members: tuple[Readback, ...],
          proof: BaseVerification) -> checkpoint.BaseBackup:
    files = {row.listing.ref.key.rsplit("/", 1)[-1]: row for row in members}
    info = files.get("backup.info")
    _require(info is not None and proof.info == info.listing.ref, "Missing final backup.info evidence")
    fields = _info(info)
    _require(fields["status"] == "DONE" and fields["server_name"] == "cloud"
             and all(fields[name] == "None" for name in ("error", "tablespaces", "parent_backup_id", "encryption"))
             and fields.get("snapshots_info", "None") == "None",
             "Expected a completed direct cloud backup without extra tablespaces, snapshots or encryption")
    system_id = _number(fields["systemid"])
    size = _number(fields["xlog_segment_size"])
    postgres_version = _number(fields["version"])
    for value in (proof.system_identifier, proof.wal_segment_size, proof.postgres_version):
        checkpoint._integer(value, 1)
    _require((system_id, size, postgres_version) == (binding.system_identifier, binding.wal_segment_size,
                                                    binding.postgres_version)
             == (proof.system_identifier, proof.wal_segment_size, proof.postgres_version),
             "Base control data, catalog or archive identity mismatch")
    timeline = _number(fields["timeline"])
    checkpoint._timeline(timeline)
    start = _lsn(fields["begin_xlog"])
    end = _lsn(fields["end_xlog"])
    checkpoint._integer(proof.end_lsn, 1)
    _require(0 < start <= end == proof.end_lsn, "Invalid or unverified backup range")
    for boundary, lsn in (("begin", start), ("end", end)):
        wal_name = fields[boundary + "_wal"]
        _require(_wal_position(wal_name, size) == (timeline, lsn // size)
                 and _number(fields[boundary + "_offset"]) == lsn % size,
                 "Backup LSN, WAL name or offset mismatch")
    # Barman serializes this field using repr(). Match the independently read
    # label directly instead of evaluating arbitrary catalog literals.
    label = proof.backup_label
    _require(type(label) is str and len(label) <= MAX_CONTROL_BYTES and fields["backup_label"] == repr(label),
             "Catalog backup label differs from the verified payload")
    # ConcurrentBackupStrategy uses the metadata's server_name (cloud for
    # direct uploads) and backup_id when constructing the PostgreSQL label.
    labels = re.findall(r"^LABEL:.*$", label, re.MULTILINE)
    _require(labels == [f"LABEL: Barman backup {fields['server_name']} {base_id}"],
             "Backup label does not identify the expected backup directory")
    starts = re.findall(r"^START WAL LOCATION: ([0-9A-Fa-f/]+) \(file ([0-9A-F]{24})\)$", label, re.MULTILINE)
    timelines = re.findall(r"^START TIMELINE: ([0-9]+)$", label, re.MULTILINE)
    _require(len(starts) == len(timelines) == 1 and _lsn(starts[0][0]) == start
             and starts[0][1] == fields["begin_wal"] and _number(timelines[0]) == timeline,
             "Backup label does not match catalog geometry")

    _require(type(proof.members) is tuple and len(proof.members) == len(members), "Incomplete verified base file set")
    verified = checkpoint._unique(proof.members, VerifiedVersion, lambda member: member.ref)
    _require(set(verified) == {row.listing.ref for row in members}, "Incomplete or conflicting verified base file set")
    for row in members:
        _verified_version(verified[row.listing.ref], row)
    payload_names = set(files) - {"backup.info"}
    expected_names = {"data.tar.gz"} | {f"data_{index:04d}.tar.gz" for index in range(1, len(payload_names))}
    _require(payload_names == expected_names, "Missing or conflicting split base archive parts")
    began_at = _timestamp(fields["begin_time"])
    ended_at = _timestamp(fields["end_time"])
    # S3 lists object modification times at second precision, including multipart
    # initiation times. Completion is independently attested, never inferred from these timestamps.
    listed_at = info.listing.last_modified
    began_second = began_at.replace(microsecond=0)
    completed_second = listed_at.replace(microsecond=0)
    _require(began_at <= ended_at and ended_at.replace(microsecond=0) <= completed_second
             and all(began_second <= row.listing.last_modified.replace(microsecond=0) <= completed_second for row in members),
             "Base file or backup completion time is inconsistent")
    # The final metadata object can be uploaded later within its listing second.
    # Use the conservative upper bound when selecting a backup for a checkpoint cut.
    return checkpoint.BaseBackup(base_id, timeline, start, end, completed_second + timedelta(seconds=1), True, tuple(sorted(verified)))


def adapt_archive(expected: ArchiveBinding, observation: ArchiveObservation) -> Catalog:
    """Return a fully evidenced current archive or refuse inconsistent input."""
    checkpoint._record(expected, ArchiveBinding)
    checkpoint._record(observation, ArchiveObservation)
    checkpoint._record(observation.binding, ArchiveBinding)
    _require(observation.binding == expected and observation.complete is True,
             "Archive binding mismatch or incomplete version listing")
    checkpoint._scope(expected.scope, expected.scope)
    _require(expected.database in checkpoint.DATABASES and type(expected.server_name) is str
             and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", expected.server_name) is not None
             and expected.prefix == f"databases/{expected.server_name}/", "Unexpected archive identity or key prefix")
    checkpoint._text(expected.bucket)
    checkpoint._integer(expected.system_identifier, 1)
    checkpoint._integer(expected.postgres_version, 180007, 180007)
    size = expected.wal_segment_size
    checkpoint._integer(size, 2**20, 2**30)
    _require(size & (size - 1) == 0, "Invalid archive WAL geometry")
    checkpoint._time(observation.observed_at)
    checkpoint._boolean(observation.active)
    _require(type(observation.objects) is tuple and len(observation.objects) <= MAX_VERSIONS,
             "Oversized or invalid archive inventory")

    groups = {}
    classified = {}
    rows = checkpoint._unique(observation.objects, Readback, lambda row: row.listing.ref)
    for ref, row in rows.items():
        listing = row.listing
        checkpoint._record(listing, VersionObservation)
        checkpoint._object_ref(ref)
        _require(ref.bucket == expected.bucket and ref.key.startswith(expected.prefix), "Object outside expected archive prefix")
        checkpoint._time(listing.last_modified)
        _require(listing.last_modified <= observation.observed_at, "Object newer than inventory observation")
        checkpoint._boolean(listing.latest)
        checkpoint._boolean(listing.delete_marker)
        kind, identity, compressed = _classify(ref.key[len(expected.prefix):], size)
        if listing.delete_marker:
            _require(listing.size is None and row.content is None and row.body is None, "Delete marker carries content")
        else:
            checkpoint._integer(listing.size, 0 if kind == "auxiliary" else 1)
            if kind != "auxiliary" or row.content is not None:
                checkpoint._content(row.content)
                _require(row.content.size == listing.size, "Readback length differs from listed version")
        groups.setdefault(ref.key, []).append(row)
        classified[ref.key] = (kind, identity, compressed)

    current = {}
    objects = []
    auxiliary = []
    for key, versions in groups.items():
        latest = [row for row in versions if row.listing.latest]
        _require(len(latest) == 1 and all(row.listing.last_modified <= latest[0].listing.last_modified for row in versions),
                 "Missing or contradictory latest archive version")
        kind, _, _ = classified[key]
        if kind == "auxiliary":
            auxiliary.extend(row.listing for row in versions)
            continue
        _require(not latest[0].listing.delete_marker, "Current archive object is hidden by a delete marker")
        current[key] = latest[0]
        for row in versions:
            listing = row.listing
            objects.append(checkpoint.ObjectVersion(expected.scope, listing.ref,
                                                    "marker" if listing.delete_marker else kind, expected.server_name,
                                                    None, row.content, listing.last_modified, listing.latest, observation.active))

    histories = {}
    wal = {}
    base_groups = {}
    for key, row in current.items():
        kind, identity, compressed = classified[key]
        if kind == "history":
            _require(identity not in histories, "Conflicting timeline history encodings")
            histories[identity] = (_history(row, identity, compressed), row.listing.ref)
        elif kind == "wal":
            _require(identity not in wal, "Conflicting WAL segment encodings")
            wal[identity] = (row, compressed)
        else:
            base_groups.setdefault(identity, []).append(row)
    normalized_histories = []
    for timeline, (ancestry, ref) in sorted(histories.items()):
        parent, fork = ancestry[-1]
        _require(parent == 1 or (parent in histories and histories[parent][0] == ancestry[:-1]),
                 "Missing or contradictory ancestor history")
        normalized_histories.append(checkpoint.TimelineHistory(timeline, parent, fork, ref))

    _require(type(observation.wal) is tuple and len(observation.wal) <= MAX_VERSIONS
             and type(observation.bases) is tuple and len(observation.bases) <= MAX_VERSIONS,
             "Oversized physical evidence inventory")
    wal_proofs = checkpoint._unique(observation.wal, WalVerification, lambda proof: proof.version.ref)
    _require(set(wal_proofs) == {row.listing.ref for row, _ in wal.values()}, "Missing or extraneous WAL byte evidence")
    normalized_wal = []
    wal_numbers = {}
    for (timeline, number), (row, compressed) in sorted(wal.items()):
        proof = wal_proofs[row.listing.ref]
        _verified_version(proof.version, row)
        for value in (proof.decoded_size, proof.system_identifier, proof.segment_size,
                      proof.page_address, proof.header_timeline):
            checkpoint._integer(value)
        _require(timeline == 1 or timeline in histories, "WAL lacks its timeline history")
        segment_start = number * size
        # An ancestor's header in a mid-segment fork cannot distinguish the
        # copied prefix followed by child WAL from an unchanged parent segment.
        # Require transition evidence from a future reader before supporting it.
        if timeline != 1:
            _require(segment_start >= histories[timeline][0][-1][1],
                     "WAL segment overlaps or precedes an unverified timeline transition")
        _require((proof.decoded_size, proof.system_identifier, proof.segment_size, proof.page_address, proof.header_timeline)
                 == (size, expected.system_identifier, size, segment_start, timeline)
                 and (compressed or row.content.size == size), "WAL byte evidence contradicts segment geometry or lineage")
        normalized_wal.append(checkpoint.WalSegment(timeline, number, row.listing.ref))
        wal_numbers.setdefault(timeline, []).append(number)

    base_proofs = checkpoint._unique(observation.bases, BaseVerification, lambda proof: proof.info)
    normalized_bases = []
    for base_id, members in sorted(base_groups.items()):
        info_key = f"{expected.prefix}base/{base_id}/backup.info"
        info = current.get(info_key)
        _require(info is not None and info.listing.ref in base_proofs, "Missing independent complete base evidence")
        base = _base(expected, base_id, tuple(members), base_proofs.pop(info.listing.ref))
        first, last = base.start_lsn // size, base.end_lsn // size
        numbers = wal_numbers.get(base.timeline, ())
        available = bisect_right(numbers, last) - bisect_left(numbers, first)
        _require(available == last - first + 1, "Missing verified WAL within base backup range")
        normalized_bases.append(base)
    _require(not base_proofs, "Extraneous base backup evidence")

    archive = checkpoint.Archive(expected.scope, expected.database, expected.system_identifier, expected.server_name,
                                 size, observation.active, tuple(normalized_histories), tuple(normalized_bases), tuple(normalized_wal))
    versions = tuple(sorted(objects, key=lambda version: version.ref))
    # Check the result against the planner's own structural invariants.
    checked, _ = checkpoint._validate_objects(versions, expected.scope, observation.observed_at)
    checkpoint._archive(archive, checked, expected.scope, observation.observed_at)
    return Catalog(archive, versions, tuple(sorted(auxiliary, key=lambda version: version.ref)))
