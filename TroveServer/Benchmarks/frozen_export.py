# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT
"""Measure one frozen export through the CLI against a local synthetic study."""
import argparse
import hashlib
import io
import json
import re
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid


CHUNK_SIZE = 64 * 1024
MAX_JSON_OBJECT_CHARS = 8 * 1024 * 1024
PAGE_SIZE = 100
# Files every frozen archive holds exactly once, before codebook.json.
REQUIRED_FILES = ("clinical-membership.ndjson", "omission-counts.ndjson")


def stream_identity(stream):
    digest = hashlib.sha256()
    byte_count = 0
    while chunk := stream.read(CHUNK_SIZE):
        digest.update(chunk)
        byte_count += len(chunk)
    return byte_count, digest.hexdigest()


def verify_archive_manifest(stream, receipts, summary):
    """Read the capture and one receipt at a time in the writer's field order."""
    decoder = json.JSONDecoder()
    pending = ""

    def expect(token):
        nonlocal pending
        pending = pending.lstrip(" \t\r\n")
        while len(pending) < len(token):
            chunk = stream.read(CHUNK_SIZE)
            if not chunk:
                break
            pending = (pending + chunk).lstrip(" \t\r\n")
        if not pending.startswith(token):
            raise ValueError(f"Archive manifest is malformed near {token!r}")
        pending = pending[len(token):]

    def read_object():
        nonlocal pending
        expect("{")
        pending = "{" + pending
        while True:
            try:
                value, end = decoder.raw_decode(pending)
            except json.JSONDecodeError as error:
                remaining = MAX_JSON_OBJECT_CHARS - len(pending)
                if remaining <= 0:
                    raise ValueError("Archive manifest object exceeds the metadata budget") from error
                chunk = stream.read(min(remaining, max(CHUNK_SIZE, len(pending))))
                if not chunk:
                    raise ValueError("Archive manifest contains an invalid JSON object") from error
                pending += chunk
            else:
                pending = pending[end:]
                return value

    expect("{")
    expect('"formatVersion"')
    expect(":")
    expect("1")
    expect(",")
    expect('"capture"')
    expect(":")
    capture = read_object()
    for key in ("id", "studyId"):
        if uuid.UUID(str(capture.get(key, ""))) != uuid.UUID(summary[key]):
            raise ValueError(f"Archive manifest capture differs from the export summary for {key}")
    expect(",")
    expect('"files"')
    expect(":")
    expect("[")
    receipts.seek(0)
    for index, line in enumerate(receipts, start=1):
        if index > 1:
            expect(",")
        entry = read_object()
        if type(entry.get("byteCount")) is not int or entry != json.loads(line):
            raise ValueError(f"Archive receipt {index} differs in path, order, size or SHA-256")
    expect("]")
    expect("}")
    if pending.strip(" \t\r\n") or any(
        chunk.strip(" \t\r\n") for chunk in iter(lambda: stream.read(CHUNK_SIZE), "")
    ):
        raise ValueError("Archive manifest has an invalid ending")


def verify_download(stream, summary):
    """Verify a seekable download against its outer identity and embedded receipts."""
    stream.seek(0)
    if stream_identity(stream) != (summary["byteCount"], summary["sha256"]):
        raise ValueError("Download size or SHA-256 differs from the export summary")
    stream.seek(0)
    try:
        with tarfile.open(fileobj=stream, mode="r:") as archive, tempfile.TemporaryFile() as receipts:
            sequence = 0
            previous = None
            required = set()
            while (member := archive.next()) is not None:
                # The benchmark only needs the current metadata, even on older Python versions.
                archive.members.clear()
                if member.type != tarfile.REGTYPE:
                    raise ValueError("Archive contains a member other than a regular file")
                with archive.extractfile(member) as content:
                    if member.name == "manifest.json":
                        if missing := [name for name in REQUIRED_FILES if name not in required]:
                            raise ValueError(f"Archive is missing {', '.join(missing)}")
                        if previous != "codebook.json":
                            raise ValueError("Archive requires codebook.json immediately before manifest.json")
                        with io.TextIOWrapper(content, encoding="utf-8", newline="") as manifest:
                            verify_archive_manifest(manifest, receipts, summary)
                        break
                    sequence += 1
                    if member.name in REQUIRED_FILES:
                        if member.name in required:
                            raise ValueError(f"Archive contains more than one {member.name}")
                        required.add(member.name)
                    if previous == "codebook.json" or (
                        member.name not in ("codebook.json", *REQUIRED_FILES)
                        and not re.fullmatch(
                            rf"(?:definitions/{sequence}/[^/]+|data/(?:[A-Za-z0-9-]+/)+part-[1-9][0-9]*-{sequence}\.ndjson)",
                            member.name,
                        )
                    ):
                        raise ValueError(f"Archive member {sequence} has an unexpected path or order")
                    size, digest = stream_identity(content)
                    if size != member.size:
                        raise ValueError(f"Archive member {sequence} differs from its tar size")
                    receipts.write(json.dumps({"path": member.name, "byteCount": size, "sha256": digest}).encode() + b"\n")
                previous = member.name
            else:
                raise ValueError("Archive is missing manifest.json")
            stream.seek(archive.offset)
            trailer_size = 2 * tarfile.BLOCKSIZE
            if stream.read(trailer_size) != bytes(trailer_size) or stream.read(1):
                raise ValueError("Archive must end with two zero blocks after manifest.json")
    except tarfile.TarError as error:
        raise ValueError("Download is not a complete PAX tar archive") from error


def verify_index(fetch_page, job_id, record_count):
    """Check logical projection record numbering and pagination."""
    offset = 0
    while True:
        page = fetch_page(offset)
        if uuid.UUID(page["exportId"]) != uuid.UUID(job_id):
            raise ValueError("Export page belongs to a different job")
        members = page["members"]
        end = offset + len(members)
        if len(members) > PAGE_SIZE or end > record_count or any(
            member["line"] != line for line, member in enumerate(members, start=offset + 1)
        ):
            raise ValueError("Export index record count or order is inconsistent")
        next_offset = page.get("nextOffset")
        if next_offset is None and end == record_count:
            return
        if not members or next_offset != end or end >= record_count:
            raise ValueError("Export index pagination is inconsistent")
        offset = end


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--trove", default="trove")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--study", type=uuid.UUID, required=True)
    args = parser.parse_args()
    credential = sys.stdin.buffer.readline(65537)
    if not credential.strip() or len(credential) > 65536 or not 1 <= args.port <= 65535:
        parser.error("A local port and credential on standard input are required")
    options = ["--server", f"http://127.0.0.1:{args.port}/api/v0", "--allow-insecure-loopback",
               "--study", str(args.study), "--token-stdin"]
    elapsed = {}

    def measure(verb, *arguments, output=subprocess.PIPE):
        start = time.perf_counter()
        response = subprocess.run([args.trove, "export", verb, *options, *arguments], input=credential,
                                  stdout=output,
                                  stderr=subprocess.DEVNULL, check=False)
        elapsed[verb] = round(elapsed.get(verb, 0) + (time.perf_counter() - start) * 1000, 2)
        if response.returncode:
            sys.exit(f"Export {verb} failed with exit code {response.returncode}")
        if response.stdout is not None:
            return json.loads(response.stdout)

    job = measure("create", "--queue-only", "--request-id", str(uuid.uuid4()))
    job_id = str(uuid.UUID(job["id"]))
    manifest = measure("execute", job_id)
    if uuid.UUID(manifest["id"]) != uuid.UUID(job_id) or uuid.UUID(manifest["studyId"]) != args.study or manifest["status"] != "ready":
        raise ValueError("Export manifest does not match the requested study and job")
    verify_index(
        lambda offset: measure("page", job_id, "--offset", str(offset), "--limit", str(PAGE_SIZE)),
        job_id,
        manifest["recordCount"],
    )
    with tempfile.TemporaryFile() as download:
        measure("download", job_id, output=download)
        verify_download(download, manifest)
    print(json.dumps({"records": manifest["recordCount"], "bytes": manifest["byteCount"], "milliseconds": elapsed}))


if __name__ == "__main__":
    main()
