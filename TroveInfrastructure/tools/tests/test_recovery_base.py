# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Synthetic, in-memory Barman base parts and independent source receipts."""

from dataclasses import replace
import gzip
import hashlib
from io import BytesIO
from pathlib import Path
import struct
import sys
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_base as base  # noqa: E402
import recovery_catalog as catalog  # noqa: E402
from recovery_checkpoint import Refusal  # noqa: E402
from test_recovery_catalog import BINDING, Fixture, ID, SIZE, SYSTEM, proof_of, readback  # noqa: E402


CONTROL = struct.pack("<QII", SYSTEM, 1800, 202506291) + bytes(8192 - 16)
VERIFIED = base.VerifiedControl("sha256:" + hashlib.sha256(CONTROL).hexdigest(), SYSTEM, SIZE)


class NativeControlTests(unittest.TestCase):
    report = (f"pg_control version number: 1800\nCatalog version number: 202506291\n"
              f"Database system identifier: {SYSTEM}\nDatabase block size: 8192\nWAL block size: 8192\n"
              "Blocks per segment of large relation: 131072\n"
              f"Maximum data alignment: 8\nBytes per WAL segment: {SIZE}\n").encode()

    def run_mock(self, report=None, stderr=b"", version=b"pg_controldata (PostgreSQL) 18.7\n", code=0):
        with TemporaryDirectory() as directory:
            executable = Path(directory) / "pg_controldata"
            marker = Path(directory) / "metadata-path"
            executable.write_text(f"#!{sys.executable}\n"
                                  "from pathlib import Path\nimport os, sys\n"
                                  f"if sys.argv[1] == '--version':\n    sys.stdout.buffer.write({version!r})\n    sys.exit(0)\n"
                                  "path = Path(sys.argv[1]) / 'global' / 'pg_control'\n"
                                  f"Path({str(marker)!r}).write_text(str(path.parent.parent))\n"
                                  f"assert path.read_bytes() == {CONTROL!r}\n"
                                  "assert path.stat().st_mode & 0o777 == 0o600\n"
                                  "assert os.environ['LC_ALL'] == 'C' and os.environ['TZ'] == 'UTC'\n"
                                  f"sys.stdout.buffer.write({(self.report if report is None else report)!r})\n"
                                  f"sys.stderr.buffer.write({stderr!r})\nsys.exit({code})\n")
            executable.chmod(0o700)
            try:
                return base.verify_native_control(CONTROL, executable)
            finally:
                if marker.exists():
                    self.assertFalse(Path(marker.read_text()).exists())

    def test_native_control_binds_bytes_and_geometry(self):
        self.assertEqual(self.run_mock(), VERIFIED)

    def test_native_control_refuses_mismatches_and_never_discloses_reader_diagnostic(self):
        for options in ({"stderr": b"PRIVATE CRC diagnostic"}, {"code": 1},
                        {"version": b"pg_controldata (PostgreSQL) 18.6\n"},
                        {"report": self.report.replace(b"WAL block size: 8192", b"WAL block size: 4096")},
                        {"report": self.report.replace(b"Blocks per segment of large relation: 131072", b"Blocks per segment of large relation: 65536")},
                        {"report": self.report.replace(b"Blocks per segment of large relation: 131072\n", b"")},
                        {"report": self.report.replace(str(SYSTEM).encode(), b"123")},
                        {"report": self.report + b"Database block size: 8192\n"},
                        {"report": self.report.replace(str(SIZE).encode(), b"123")},
                        {"report": b"PRIVATE" * 10000}, {"stderr": b"PRIVATE" * 10000},
                        {"report": b"PRIVATE unreadable data"}):
            with self.subTest(options=options), self.assertRaises(Refusal) as error:
                self.run_mock(**options)
            self.assertNotIn("PRIVATE", str(error.exception))


def archive(*entries):
    output = BytesIO()
    with tarfile.open(fileobj=output, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for name, data in entries:
            member = name if isinstance(name, tarfile.TarInfo) else tarfile.TarInfo(name)
            if data is None:
                member.type = tarfile.DIRTYPE
                member.mtime = 1790000000.125
                tar.addfile(member)
            else:
                member.size = len(data)
                tar.addfile(member, BytesIO(data))
    return output.getvalue()


class ShortReads(BytesIO):
    def read(self, size=-1):
        if not 0 < size <= 65536:
            raise AssertionError("Unbounded read")
        return super().read(min(size, 17))


class BaseStreamTests(unittest.TestCase):
    def setUp(self):
        self.fixture = Fixture()
        self.label = ("backup_label", self.fixture.label.encode())
        self.control = ("global/pg_control", CONTROL)
        self.first = archive((".", None), ("./PG_VERSION", b"18\n"), ("base/1/123", bytes(200_000)))
        self.last = archive(("global", None), self.control, self.label)
        self.prepare(self.first, self.last)

    def prepare(self, *parts, fields=None, compressed=False):
        self.streams = {}
        self.opened = []
        self.checked = []
        payload = []
        for i, part in enumerate(parts):
            raw = part if compressed else gzip.compress(part, mtime=0)
            name = "data.tar.gz" if not i else f"data_{i:04d}.tar.gz"
            row = replace(readback(f"base/{ID}/{name}", raw, version=f"version-{i}"), body=None)
            payload.append(row)
            self.streams[row.listing.ref] = raw
        self.observation = self.fixture.observation(payload=tuple(payload), fields=fields)
        self.rows = self.observation.objects[:1 + len(parts)]
        self.completion = base.BaseCompletion(proof_of(self.rows[0]), tuple(map(proof_of, payload)),
                                              180007, self.fixture.end)

    def open_part(self, ref):
        stream = ShortReads(self.streams[ref])
        self.opened.append(stream)
        return stream

    def control_reader(self, raw):
        # Stand-in only for this exact fixture. No native format or CRC claim.
        if raw != CONTROL:
            raise Refusal("Synthetic reader rejected control")
        self.checked.append(raw)
        return VERIFIED

    def verify(self, **changes):
        args = dict(binding=BINDING, completion=self.completion, readbacks=self.rows,
                    open_part=self.open_part, verify_control=self.control_reader)
        return base.verify_base_streams(**(args | changes))

    def test_complete_split_base_binds_exact_versions_and_feeds_catalog(self):
        result = self.verify(readbacks=self.rows[::-1])
        self.assertEqual(result, self.observation.bases[0])
        self.assertEqual(self.checked, [CONTROL])
        self.assertEqual(len(self.opened), 2)
        self.assertTrue(all(stream.closed for stream in self.opened))
        normalized = catalog.adapt_archive(BINDING, replace(self.observation, bases=(result,)))
        self.assertEqual(normalized.archive.bases[0].end_lsn, self.fixture.end)

    def test_single_part_with_short_incompressible_reads(self):
        data = hashlib.shake_256(b"synthetic").digest(150_000)
        self.prepare(archive(("base/123/456", data), self.control, ("./backup_label", self.label[1])))
        self.assertEqual(self.verify(), self.observation.bases[0])

    def test_cloud_native_pg_group_owned_directories(self):
        directory = tarfile.TarInfo("global")
        directory.mode = 0o2770
        self.prepare(self.first, archive((directory, None), self.control, self.label))
        self.assertEqual(self.verify(), self.observation.bases[0])
        for mode, directory_entry in ((0o2770, False), (0o4770, True), (0o1770, True)):
            with self.subTest(mode=mode, directory=directory_entry):
                entry = tarfile.TarInfo("unsafe")
                entry.mode = mode
                self.prepare(self.first, archive((entry, None if directory_entry else b"x"), self.control, self.label))
                with self.assertRaises(Refusal):
                    self.verify()

    def test_callbacks_do_not_return_private_diagnostics(self):
        sentinel = "private-fixture-diagnostic"

        def fail(*_):
            raise RuntimeError(sentinel)

        class ReadFailure(BytesIO):
            read = fail

        class CloseFailure(BytesIO):
            def close(self):
                super().close()
                fail()

        for override in ({"open_part": fail}, {"verify_control": fail},
                         {"open_part": lambda ref: ReadFailure(self.streams[ref])},
                         {"open_part": lambda ref: CloseFailure(self.streams[ref])}):
            with self.subTest(override=next(iter(override))), self.assertRaises(Refusal) as failure:
                self.verify(**override)
            self.assertNotIn(sentinel, str(failure.exception))

    def test_independent_receipt_required_before_opening_any_part(self):
        receipt = self.completion
        first, last = receipt.parts
        other = replace(last, ref=replace(last.ref, version_id="foreign"))
        for parts in ((), (first,), (first, first), (last, first), (first, other),
                      (first, replace(last, sha256=first.sha256))):
            with self.subTest(parts=parts), self.assertRaises(Refusal):
                self.verify(completion=replace(receipt, parts=parts))
        for rows in (self.rows[:-1], (*self.rows, self.rows[-1]), (*self.rows[:2], self.rows[1])):
            with self.assertRaises(Refusal):
                self.verify(readbacks=rows)
        for change in ({"postgres_version": 180006}, {"end_lsn": None},
                       {"info": replace(receipt.info, sha256=last.sha256)}):
            with self.subTest(change=change), self.assertRaises(Refusal):
                self.verify(completion=replace(receipt, **change))
        self.assertFalse(self.opened)

    def test_foreign_and_noncurrent_versions_even_with_matching_receipt(self):
        info, first, last = self.rows
        listing = last.listing
        ref = listing.ref
        for invalid in (replace(listing, latest=False), replace(listing, delete_marker=True),
                        replace(listing, size=listing.size + 1), replace(listing, ref=replace(ref, version_id="null")),
                        replace(listing, ref=replace(ref, bucket="foreign")),
                        replace(listing, ref=replace(ref, key=ref.key.replace("0001.tar", "0002.tar"))),
                        replace(listing, ref=replace(ref, key=ref.key.replace(ID, "20261219T100000")))):
            row = replace(last, listing=invalid)
            receipt = replace(self.completion, parts=(proof_of(first), proof_of(row)))
            with self.subTest(invalid=invalid), self.assertRaises(Refusal):
                self.verify(readbacks=(info, first, row), completion=receipt)
        with self.assertRaises(Refusal):
            self.verify(readbacks=(replace(info, body=info.body + b"\n"), first, last))
        self.assertFalse(self.opened)

    def test_raw_length_digest_and_io_errors(self):
        ref = self.completion.parts[0].ref
        raw = self.streams[ref]
        altered = raw[:4] + b"\x01" + raw[5:]  # Different gzip timestamp, same decoded bytes.
        for data in (raw[:-1], raw + b"x", altered):
            self.streams[ref] = data
            with self.subTest(length=len(data)), self.assertRaises(Refusal):
                self.verify()

        class Broken(BytesIO):
            def read(self, size=-1):
                raise OSError("synthetic read failure")

            def __exit__(self, *args):
                return True

        with self.assertRaises(Refusal):
            self.verify(open_part=lambda key: Broken() if key == ref else self.open_part(key))
        self.assertFalse(self.checked)

    def test_reader_cannot_exceed_requested_size_or_return_nonbytes(self):
        class InvalidRead(BytesIO):
            def read(self, size=-1):
                return data

        for data in (None, "text", bytes(65537)):
            with self.assertRaises(Refusal):
                self.verify(open_part=lambda ref: InvalidRead())

    def test_gzip_integrity_even_when_receipt_matches_corruption(self):
        raw = gzip.compress(self.last, mtime=0)
        for data in (raw[:-1], raw[:-8] + bytes(8), raw + b"\0", raw + raw, self.last):
            self.prepare(data, compressed=True)
            with self.subTest(length=len(data)), self.assertRaises(Refusal):
                self.verify()
            self.assertFalse(self.checked)

    def test_aggregate_stored_decoded_and_member_limits(self):
        for key, value in (("MAX_BASE_BYTES", sum(map(len, self.streams.values())) - 1),
                           ("MAX_BASE_BYTES", len(self.first) + len(self.last) - 1), ("MAX_MEMBERS", 5)):
            with self.subTest(key=key, value=value), patch.object(base, key, value), self.assertRaises(Refusal):
                self.verify()
        with patch.object(base, "MAX_BASE_BYTES", len(self.first) + len(self.last)):
            self.assertEqual(self.verify(), self.observation.bases[0])

    def test_tar_header_padding_truncation_and_hidden_members(self):
        data = archive(self.label, self.control)
        end = 1024 + 512 + len(CONTROL)
        for malformed in (b"x" + data[1:], data[:end - 1], data[:end], data[:end + 512],
                          data[:1023] + b"x" + data[1024:], data[:-1], data + data,
                          data[:-1] + b"x", data + bytes(tarfile.RECORDSIZE)):
            self.prepare(malformed)
            with self.subTest(length=len(malformed)), self.assertRaises(Refusal):
                self.verify()
        self.prepare(archive(), self.last)
        with self.assertRaises(Refusal):
            self.verify()

    def test_duplicate_aliases_and_parent_conflicts_across_parts(self):
        for entry in (self.control, ("./backup_label", b"x"), ("global", b"x"),
                      ("backup_label/child", b"x"), ("global/pg_control/child", b"x"),
                      ("foreign/backup_label", b"x"), ("foreign/global/pg_control", CONTROL),
                      ("global/pg_control", None)):
            self.prepare(archive(entry), self.last)
            with self.subTest(entry=entry[0]), self.assertRaises(Refusal):
                self.verify()
        self.prepare(self.first, archive(("PG_VERSION", b"18\n"), self.control, self.label))
        with self.assertRaises(Refusal):
            self.verify()

    def test_foreign_version_markers_and_tablespaces(self):
        for name in ("./PG_VERSION", "base/1/PG_VERSION", "tablespace_map", "pg_tblspc/123/data"):
            self.prepare(archive((name, b"17\n")), self.last)
            with self.subTest(name=name), self.assertRaises(Refusal):
                self.verify()

    def test_rejects_unsafe_names_special_types_and_pax_overrides(self):
        for path in ("/absolute", "../escape", "base/../other", "a//b", "a/./b", "a\\b", "a\0hidden", "a\nb"):
            self.prepare(archive((path, b"x"), self.label, self.control))
            with self.subTest(path=path), self.assertRaises(Refusal):
                self.verify()
        for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.FIFOTYPE, tarfile.CHRTYPE, tarfile.GNUTYPE_SPARSE):
            member = tarfile.TarInfo("unsafe")
            member.type = kind
            self.prepare(archive((member, b""), self.label, self.control))
            with self.subTest(kind=kind), self.assertRaises(Refusal):
                self.verify()
        for key, value in (("path", "backup_label"), ("size", "1"), ("GNU.sparse.map", "0,1")):
            member = tarfile.TarInfo("other")
            member.pax_headers = {key: value}
            self.prepare(archive((member, b"x"), self.label, self.control))
            with self.subTest(key=key), self.assertRaises(Refusal):
                self.verify()

    def test_missing_incompatible_or_unverified_control(self):
        for raw in (b"", CONTROL[:-1], CONTROL + b"x", bytes(8192), CONTROL[:-1] + b"x"):
            self.prepare(archive(self.label, (self.control[0], raw)))
            with self.subTest(length=len(raw)), self.assertRaises(Refusal):
                self.verify()
        for entry in (self.label, self.control):
            self.prepare(archive(entry))
            with self.assertRaises(Refusal):
                self.verify()
        self.prepare(self.last)
        with self.assertRaises(Refusal):
            self.verify(verify_control=None)
        for result in (None, True, replace(VERIFIED, sha256="sha256:" + "0" * 64),
                       replace(VERIFIED, wal_segment_size=SIZE * 2), replace(VERIFIED, system_identifier=SYSTEM + 1)):
            with self.subTest(result=result), self.assertRaises(Refusal):
                self.verify(verify_control=lambda raw: result)

    def test_label_and_completion_must_agree_with_final_info(self):
        label = self.fixture.label
        for raw in (b"", b"\xff", bytes(base.LABEL_BYTES + 1), label.replace(ID, "20261218T110000").encode(),
                    label.replace("streamed", "unknown").encode(), label.encode() + b"START TIMELINE: invalid\n",
                    label.replace("CHECKPOINT LOCATION: 0/1000028", "CHECKPOINT LOCATION: 0/3000000").encode()):
            self.prepare(archive(("backup_label", raw), self.control), fields={"backup_label": repr(raw.decode("latin1"))})
            with self.subTest(length=len(raw)), self.assertRaises(Refusal):
                self.verify()
        for fields in ({"backup_label": repr(label + "x")}, {"status": "STARTED"}, {"systemid": str(SYSTEM + 1)}):
            self.prepare(self.last, fields=fields)
            with self.subTest(fields=fields), self.assertRaises(Refusal):
                self.verify()
        self.prepare(self.last)
        with self.assertRaises(Refusal):
            self.verify(completion=replace(self.completion, end_lsn=self.fixture.end + 1))


if __name__ == "__main__":
    unittest.main()
