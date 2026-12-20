# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Stream independently attested Barman 3.20.1 direct-cloud base backups."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
import hashlib
import os
from pathlib import Path
import re
import selectors
import struct
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import time
from typing import BinaryIO, Callable, Iterator
import zlib

import recovery_catalog as catalog
import recovery_checkpoint as checkpoint
from recovery_inventory import VersionObservation


# Aggregate limits across all parts, including directory entries and tar padding.
MAX_BASE_BYTES = 64 * 1024**3
MAX_MEMBERS = 100_000
CONTROL_BYTES = 8192
LABEL_BYTES = 4096
BLOCK = tarfile.BLOCKSIZE
CHUNK = catalog.STREAM_CHUNK_BYTES
_require = checkpoint._require


@dataclass(frozen=True)
class BaseCompletion:
    """Independent upload receipt and source observations for a single backup.

    Supply the final backup.info version, the complete ordered payload versions
    and stored digests from upload finalization, the source server_version_num
    and the backup stop LSN. Never derive this receipt from listing contiguous
    keys, the last tar member, or backup.info.
    """

    info: catalog.VerifiedVersion
    parts: tuple[catalog.VerifiedVersion, ...]
    postgres_version: int
    end_lsn: int


@dataclass(frozen=True)
class VerifiedControl:
    """Result of a trusted PostgreSQL 18.7 reader for these exact pg_control bytes.

    The reader must reject invalid CRC32C, incompatible native layout and
    database/WAL block geometry. A warning from pg_controldata is a failure.
    """

    sha256: str
    system_identifier: int
    wal_segment_size: int


def verify_native_control(control: bytes, executable: Path) -> VerifiedControl:
    """Read exact control bytes with the trusted PostgreSQL 18.7 pg_controldata.

    The caller identifies the executable from its verified native engine image.
    The private directory contains only the control file and is removed on every
    exit. pg_controldata can report a bad CRC without a failing exit status, so
    its diagnostic stream must also be empty.
    """
    _require(type(control) is bytes and len(control) == CONTROL_BYTES, "Invalid control-file bytes")
    _require(executable.is_absolute(), "An absolute trusted control reader path is required")
    environment = {"LC_ALL": "C", "TZ": "UTC"}

    def read(*arguments: str) -> str:
        process = None
        try:
            process = subprocess.Popen([str(executable), *arguments], env=environment, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            received = bytearray()
            deadline = time.monotonic() + 30
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ, False)
                selector.register(process.stderr, selectors.EVENT_READ, True)
                while selector.get_map():
                    remaining = deadline - time.monotonic()
                    _require(remaining > 0, "PostgreSQL control reader timed out")
                    for key, _ in selector.select(remaining):
                        chunk = os.read(key.fd, 4096)
                        if not chunk:
                            selector.unregister(key.fileobj)
                        else:
                            _require(not key.data and len(received) + len(chunk) <= 32768,
                                     "PostgreSQL control reader reported an error or excessive output")
                            received.extend(chunk)
            _require(process.wait(timeout=max(0, deadline - time.monotonic())) == 0,
                     "PostgreSQL control reader reported an error")
            return received.decode("ascii", errors="strict")
        except (OSError, subprocess.SubprocessError, UnicodeError):
            raise checkpoint.Refusal("Could not execute PostgreSQL control reader") from None
        finally:
            if process is not None:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                process.stdout.close()
                process.stderr.close()

    _require(read("--version").strip() == "pg_controldata (PostgreSQL) 18.7", "Unexpected PostgreSQL control reader version")
    with TemporaryDirectory(prefix="trove-control-") as directory:
        path = Path(directory) / "global"
        path.mkdir(mode=0o700)
        with os.fdopen(os.open(path / "pg_control", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
            stream.write(control)
        output = read(directory)

    def field(name: str) -> int:
        matches = re.findall(rf"^{re.escape(name)}:\s*([0-9]+)$", output, re.MULTILINE)
        _require(len(matches) == 1 and len(matches[0]) <= 20, "Incomplete or ambiguous PostgreSQL control reader output")
        return int(matches[0])

    system_identifier = field("Database system identifier")
    segment_size = field("Bytes per WAL segment")
    native_header = (system_identifier, field("pg_control version number"), field("Catalog version number"))
    _require(native_header == struct.unpack_from("<QII", control) and native_header[1:] == (1800, 202506291),
             "PostgreSQL control identity or engine layout differs")
    _require(field("Database block size") == 8192 and field("WAL block size") == 8192 and
             field("Blocks per segment of large relation") == 131072 and
             field("Maximum data alignment") == 8 and 1 << 20 <= segment_size <= 1 << 30 and
             not segment_size & (segment_size - 1), "Unsupported PostgreSQL block geometry")
    checkpoint._integer(system_identifier, 1)
    return VerifiedControl("sha256:" + hashlib.sha256(control).hexdigest(), system_identifier, segment_size)


def _decoded(stream: BinaryIO, content: checkpoint.Content, remaining: int) -> Iterator[bytes]:
    """Require exactly one complete gzip stream, including its trailer and raw EOF."""
    decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
    sha = hashlib.sha256()
    stored = 0
    while True:
        limit = min(CHUNK, content.size - stored + 1)
        try:
            data = stream.read(limit)
        except Exception:
            raise checkpoint.Refusal("Could not read archived base part") from None
        _require(type(data) is bytes and len(data) <= limit, "Invalid base stream read")
        if not data:
            break
        stored += len(data)
        _require(stored <= content.size, "Stored base part exceeds observed size")
        sha.update(data)
        while data:
            _require(not decoder.eof, "Trailing bytes after compressed base part")
            chunk = decoder.decompress(data, min(CHUNK, remaining + 1))
            _require(not decoder.unused_data, "Trailing bytes after compressed base part")
            tail = decoder.unconsumed_tail
            _require(chunk or len(tail) < len(data), "Base decoder did not advance")
            remaining -= len(chunk)
            _require(remaining >= 0, "Decoded base exceeds byte limit")
            if chunk:
                yield chunk
            data = tail
    _require(decoder.eof and stored == content.size and "sha256:" + sha.hexdigest() == content.sha256,
             "Incomplete gzip or differing stored base length or checksum")


def _header(block: bytes) -> tarfile.TarInfo:
    # The pinned uploader uses Python's PAX writer. Parse one physical header
    # at a time so extensions cannot trigger recursive parsing or unbounded reads.
    try:
        member = tarfile.TarInfo.frombuf(block, "ascii", "strict")
        canonical = member.tobuf(tarfile.USTAR_FORMAT)
    except (tarfile.TarError, ValueError, OverflowError):
        raise checkpoint.Refusal("Malformed base tar header") from None
    forbidden_mode = 0o5000 if member.isdir() else 0o7000
    _require(block == canonical and not member.linkname and member.mode & forbidden_mode == 0,
             "Unsupported base tar header")
    return member


def _read_part(stream: BinaryIO, content: checkpoint.Content, remaining: int,
               paths: dict[str, bool], evidence: dict[str, bytes]) -> int:
    chunks = _decoded(stream, content, remaining)
    buffer = bytearray()
    consumed = 0

    def take(size: int) -> bytes:
        nonlocal consumed
        while len(buffer) < size:
            data = next(chunks, None)
            _require(data is not None, "Truncated base tar")
            buffer.extend(data)
        consumed += size
        result = bytes(buffer[:size])
        del buffer[:size]
        return result

    initial = len(paths)
    while True:
        block = take(BLOCK)
        if block == bytes(BLOCK):
            _require(len(paths) > initial and take(BLOCK) == bytes(BLOCK), "Empty or unterminated base tar")
            # Exhaust the decoder even after the tar end marker to check gzip,
            # stored size and digest. Permit only zero record padding.
            for chunk in chunks:
                buffer.extend(chunk)
                _require(len(buffer) < tarfile.RECORDSIZE, "Excessive base tar padding")
            _require(len(buffer) < tarfile.RECORDSIZE and len(buffer) % BLOCK == 0 and not any(buffer),
                     "Invalid trailing base tar data")
            return consumed + len(buffer)

        member = _header(block)
        if member.type == tarfile.XHDTYPE:
            # Fractional mtime is the only PAX override needed for PGDATA.
            _require(member.name == "././@PaxHeader" and 0 < member.size < BLOCK, "Unsupported PAX header")
            record = take(member.size)
            match = re.fullmatch(rb"([1-9][0-9]?) mtime=[0-9]{1,11}\.[0-9]{1,9}\n", record)
            _require(match and int(match[1]) == len(record) and not any(take(BLOCK - member.size)),
                     "Invalid or unsupported PAX metadata")
            member = _header(take(BLOCK))

        directory = member.type == tarfile.DIRTYPE
        _require((directory and member.size == 0) or member.type == tarfile.REGTYPE,
                 "Unsupported base tar member type")
        name = member.name.removeprefix("./")
        _require((directory and member.name == ".") or
                 (name and all(item not in ("", ".", "..") for item in name.split("/"))
                  and re.fullmatch(r"[A-Za-z0-9_./+-]+", name)), "Unsafe base tar path")
        _require(name != "tablespace_map" and not name.startswith("pg_tblspc/"),
                 "Unexpected tablespace in direct base backup")
        _require(len(paths) < MAX_MEMBERS and name not in paths, "Excessive or duplicate base tar members")
        paths[name] = directory
        basename = name.rsplit("/", 1)[-1]
        if basename in ("pg_control", "backup_label"):
            _require(not directory and ((name == "global/pg_control" and member.size == CONTROL_BYTES)
                                        or (name == "backup_label" and 0 < member.size <= LABEL_BYTES)),
                     "Unexpected base control member")
            evidence[name] = take(member.size)
        elif basename == "PG_VERSION":
            _require(not directory and member.size == 3 and take(3) == b"18\n", "Foreign PG_VERSION")
        else:
            size = member.size
            while size:
                size -= len(take(min(size, CHUNK)))
        _require(not any(take(-member.size % BLOCK)), "Invalid base tar member padding")


def _label(raw: bytes, end_lsn: int) -> str:
    # PostgreSQL 18.7 build_backup_content() for a full streamed backup.
    try:
        label = raw.decode("ascii")
        match = re.fullmatch(
            r"START WAL LOCATION: ([0-9A-F]+/[0-9A-F]+) \(file [0-9A-F]{24}\)\n"
            r"CHECKPOINT LOCATION: ([0-9A-F]+/[0-9A-F]+)\nBACKUP METHOD: streamed\n"
            r"BACKUP FROM: (?:primary|standby)\nSTART TIME: ([0-9-]{10} [0-9:]{8}) [A-Za-z0-9+-]+\n"
            r"LABEL: Barman backup cloud [0-9]{8}T[0-9]{6}\nSTART TIMELINE: [0-9]+\n", label)
        if match:
            datetime.strptime(match[3], "%Y-%m-%d %H:%M:%S")
    except ValueError:
        raise checkpoint.Refusal("Invalid base backup label") from None
    _require(match and 0 < catalog._lsn(match[1]) <= catalog._lsn(match[2]) <= end_lsn,
             "Invalid base backup label or checkpoint")
    return label


def verify_base_streams(binding: catalog.ArchiveBinding, completion: BaseCompletion,
                        readbacks: tuple[catalog.Readback, ...], *,
                        open_part: Callable[[checkpoint.ObjectRef], BinaryIO],
                        verify_control: Callable[[bytes], VerifiedControl]) -> catalog.BaseVerification:
    """Verify one complete base against independent exact-version readbacks.

    The caller supplies the current final backup.info with its body, all part
    readbacks, an opener returning a fresh binary stream for each requested
    immutable version and a trusted control reader. This function closes each
    stream. Archive ownership, live readback under exclusion,
    completion attestation and PostgreSQL replay remain caller obligations.
    """
    checkpoint._record(binding, catalog.ArchiveBinding)
    checkpoint._record(completion, BaseCompletion)
    _require(callable(open_part) and callable(verify_control), "Missing base or PostgreSQL control reader")
    checkpoint._scope(binding.scope, binding.scope)
    checkpoint._integer(binding.postgres_version, 180007, 180007)
    checkpoint._integer(completion.postgres_version, 180007, 180007)
    checkpoint._integer(completion.end_lsn, 1)
    checkpoint._integer(binding.system_identifier, 1)
    size = binding.wal_segment_size
    checkpoint._integer(size, 2**20, 2**30)
    _require(size & (size - 1) == 0 and binding.database in checkpoint.DATABASES and type(binding.server_name) is str
             and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", binding.server_name)
             and binding.prefix == f"databases/{binding.server_name}/", "Invalid base archive binding")
    _require(type(completion.parts) is tuple and 0 < len(completion.parts) < catalog.MAX_VERSIONS
             and type(readbacks) is tuple and len(readbacks) == 1 + len(completion.parts),
             "Incomplete or excessive base receipt or readbacks")
    rows = checkpoint._unique(readbacks, catalog.Readback, lambda row: row.listing.ref)
    members = (completion.info, *completion.parts)
    stored = 0
    for index, version in enumerate(members):
        checkpoint._record(version, catalog.VerifiedVersion)
        ref = version.ref
        checkpoint._object_ref(ref)
        _require(ref in rows and ref.bucket == binding.bucket and ref.key.startswith(binding.prefix),
                 "Missing or foreign base version")
        row = rows[ref]
        checkpoint._record(row.listing, VersionObservation)
        checkpoint._time(row.listing.last_modified)
        checkpoint._integer(row.listing.size, 1)
        checkpoint._content(row.content)
        catalog._verified_version(version, row)
        _require(row.listing.latest is True and row.listing.delete_marker is False
                 and row.content.size == row.listing.size, "Invalid current base readback")
        if index == 0:
            kind, base_id, _ = catalog._classify(ref.key[len(binding.prefix):], size)
            _require(kind == "base" and ref.key.endswith("/backup.info"), "Expected final backup.info")
            prefix = ref.key.removesuffix("backup.info")
            catalog._body(row, catalog.MAX_CONTROL_BYTES)
        else:
            name = "data.tar.gz" if index == 1 else f"data_{index - 1:04d}.tar.gz"
            _require(ref.key == prefix + name and row.body is None, "Unexpected base part or split order")
            stored += row.content.size
            _require(stored <= MAX_BASE_BYTES, "Stored base exceeds byte limit")

    paths = {}
    evidence = {}
    remaining = MAX_BASE_BYTES
    try:
        for part in completion.parts:
            try:
                stream = open_part(part.ref)
            except Exception:
                raise checkpoint.Refusal("Could not open archived base part") from None
            try:
                remaining -= _read_part(stream, rows[part.ref].content, remaining, paths, evidence)
            finally:
                try:
                    stream.close()
                except Exception:
                    raise checkpoint.Refusal("Could not close archived base part") from None
    except (OSError, EOFError, zlib.error):
        raise checkpoint.Refusal("Could not validate compressed base part") from None
    for path in paths:
        parent = path.rpartition("/")[0]
        while parent:
            _require(paths.get(parent, True), "File conflicts with base directory")
            parent = parent.rpartition("/")[0]
    _require(len(evidence) == 2, "Missing backup_label or global/pg_control")
    label = _label(evidence["backup_label"], completion.end_lsn)
    control = evidence["global/pg_control"]
    # Fixed prefix from PostgreSQL 18.7 pg_control.h and catversion.h on little-endian targets.
    _require(struct.unpack_from("<QII", control) == (binding.system_identifier, 1800, 202506291),
             "Foreign PostgreSQL control header")
    try:
        verified = verify_control(control)
    except Exception:
        raise checkpoint.Refusal("Could not verify the PostgreSQL control file") from None
    checkpoint._record(verified, VerifiedControl)
    _require(verified.sha256 == "sha256:" + hashlib.sha256(control).hexdigest(), "Different verified control bytes")
    result = catalog.BaseVerification(completion.info.ref, members, verified.system_identifier,
                                      verified.wal_segment_size, completion.postgres_version, label, completion.end_lsn)
    catalog._base(binding, base_id, readbacks, result)
    return result
