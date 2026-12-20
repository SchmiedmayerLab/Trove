# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline Barman 3.20.1 catalog and independent reader evidence fixtures."""

from dataclasses import replace
from datetime import datetime, timedelta, timezone
import gzip
import hashlib
from io import BytesIO
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_catalog as catalog  # noqa: E402
import recovery_checkpoint as checkpoint  # noqa: E402
from recovery_inventory import VersionObservation  # noqa: E402


NOW = datetime(2026, 12, 19, 12, tzinfo=timezone.utc)
OBSERVED = NOW + timedelta(seconds=1)
SCOPE = checkpoint.Scope("11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222")
SIZE = 16 * 1024 * 1024
SYSTEM = 7649384389411234341
ID = "20261219T110000"
BINDING = catalog.ArchiveBinding(SCOPE, "trove", "fixture-bucket", "databases/trove-db/",
                                 "trove-db", SYSTEM, SIZE, 180007)


def readback(key, raw, *, version="current", latest=True, created=NOW):
    ref = checkpoint.ObjectRef(BINDING.bucket, BINDING.prefix + key, version)
    content = checkpoint.Content(len(raw), "sha256:" + hashlib.sha256(raw).hexdigest(), "application/octet-stream", ())
    return catalog.Readback(VersionObservation(ref, created, latest, False, len(raw)), content, raw)


def proof_of(row):
    return catalog.VerifiedVersion(row.listing.ref, row.content.sha256)


def wal_name(timeline, number, size=SIZE):
    high, low = divmod(number, (1 << 32) // size)
    return f"{timeline:08X}{high:08X}{low:08X}"


def wal(timeline, number, *, size=SIZE, header_timeline=None, raw=None):
    name = wal_name(timeline, number, size)
    # The future reader will stream a real WAL; this fixture models its evidence.
    raw = b"synthetic " + name.encode() if raw is None else raw
    row = replace(readback(f"wals/{name[:16]}/{name}.gz", raw), body=None)
    proof = catalog.WalVerification(proof_of(row), size, SYSTEM, size, number * size,
                                    timeline if header_timeline is None else header_timeline)
    return row, proof


def history(timeline, entries, *, compressed=True):
    raw = ("# synthetic timeline history\n" + "".join(f"{parent}\t{lsn}\t{reason}\n" for parent, lsn, reason in entries)).encode()
    return readback(f"wals/{timeline:08X}.history" + (".gz" if compressed else ""),
                    gzip.compress(raw, mtime=0) if compressed else raw)


def location(value):
    return f"{value >> 32:X}/{value & 0xFFFFFFFF:X}"


class Fixture:
    def __init__(self, *, size=SIZE, start=SIZE + 40, end=2 * SIZE + 128):
        self.binding = replace(BINDING, wal_segment_size=size)
        self.start, self.end = start, end
        self.label = (f"START WAL LOCATION: {location(start)} (file {wal_name(1, start // size, size)})\n"
                      f"CHECKPOINT LOCATION: {location(start)}\nBACKUP METHOD: streamed\nBACKUP FROM: primary\n"
                      f"START TIME: 2026-12-19 11:00:00 UTC\nLABEL: Barman backup cloud {ID}\nSTART TIMELINE: 1\n")
        self.fields = {
            "backup_label": repr(self.label), "begin_offset": str(start % size), "begin_time": "2026-12-19 11:00:00+00:00",
            "begin_wal": wal_name(1, start // size, size), "begin_xlog": location(start),
            "end_offset": str(end % size), "end_time": "2026-12-19 11:59:00+00:00",
            "end_wal": wal_name(1, end // size, size), "end_xlog": location(end), "error": "None",
            "server_name": "cloud", "status": "DONE", "systemid": str(SYSTEM), "tablespaces": "None",
            "timeline": "1", "version": "180007", "xlog_segment_size": str(size),
            "copy_stats": "{'copy_time_per_item': {'data': 2.0}}", "size": "None",
            "children_backup_ids": "None", "cluster_size": "None",
            "compression": "None", "config_file": "/pgdata/postgresql.conf", "data_checksums": "on",
            "deduplicated_size": "None", "encryption": "None", "hba_file": "/pgdata/pg_hba.conf",
            "ident_file": "/pgdata/pg_ident.conf", "included_files": "None", "mode": "concurrent",
            "parent_backup_id": "None", "pgdata": "/pgdata", "summarize_wal": "off",
        }
        self.data = replace(readback(f"base/{ID}/data.tar.gz", b"synthetic payload", created=NOW - timedelta(seconds=2)), body=None)
        self.split = replace(readback(f"base/{ID}/data_0001.tar.gz", b"synthetic final part", created=NOW - timedelta(seconds=1)), body=None)
        self.payload = (self.data, self.split)
        self.wal = tuple(wal(1, number, size=size) for number in range(start // size, end // size + 1))

    def observation(self, *, fields=None, omit=(), payload=None, proof_payload=None, extras=(), extra_wal=()):
        values = self.fields | (fields or {})
        for name in omit:
            del values[name]
        info = readback(f"base/{ID}/backup.info", "".join(f"{key}={value}\n" for key, value in sorted(values.items())).encode())
        payload = self.payload if payload is None else payload
        proof_payload = payload if proof_payload is None else proof_payload
        proof = catalog.BaseVerification(info.listing.ref, tuple(proof_of(row) for row in (info, *proof_payload)),
                                         SYSTEM, self.binding.wal_segment_size, 180007, self.label, self.end)
        pairs = self.wal + extra_wal
        return catalog.ArchiveObservation(self.binding, OBSERVED, True, False,
                                          (info, *payload, *(row for row, _ in pairs), *extras),
                                          (proof,), tuple(proof for _, proof in pairs))


class CatalogTests(unittest.TestCase):
    def setUp(self):
        self.fixture = Fixture()
        self.observation = self.fixture.observation()

    def adapt(self, observation=None):
        return catalog.adapt_archive(self.fixture.binding, observation or self.observation)

    def test_completed_backup_and_planner_digest(self):
        old = readback(f"base/{ID}/backup.info", b"status=STARTED\n", version="started", latest=False,
                       created=NOW - timedelta(hours=1))
        observation = self.fixture.observation(extras=(replace(old, body=None),))
        result = self.adapt(observation)
        base, = result.archive.bases
        self.assertEqual((base.base_id, base.start_lsn, base.end_lsn, base.completed_at),
                         (ID, self.fixture.start, self.fixture.end, OBSERVED))
        self.assertTrue(base.complete)
        self.assertEqual(len(base.files), 3)
        self.assertEqual(result.archive.system_identifier, SYSTEM)
        self.assertEqual(len(result.objects), 6)
        self.assertIn(old.listing.ref, {item.ref for item in result.objects})
        target = checkpoint.DatabaseTarget("trove", SYSTEM, "trove-db", ID, 1, "mark", self.fixture.end,
                                           "schema-1", "18.7", "2.32.3")
        digest = checkpoint.database_inventory_digest(target, result.archive, result.objects, OBSERVED, OBSERVED)
        self.assertRegex(digest, r"^sha256:[0-9a-f]{64}$")
        self.assertEqual(result, self.adapt(replace(observation, objects=tuple(reversed(observation.objects)))))

    def test_log_rollover_with_nondefault_segment_size(self):
        size = 32 * 1024 * 1024
        fixture = Fixture(size=size, start=(1 << 32) - 24, end=(1 << 32) + size)
        result = catalog.adapt_archive(fixture.binding, fixture.observation())
        self.assertEqual([item.number for item in result.archive.wal], [127, 128, 129])

    def test_generation_database_and_prefix_binding(self):
        for binding in (replace(BINDING, scope=replace(SCOPE, generation="33333333-3333-4333-8333-333333333333")),
                        replace(BINDING, database="keycloak"), replace(BINDING, system_identifier=SYSTEM + 1),
                        replace(BINDING, prefix="databases/trove-db-old/")):
            with self.subTest(binding=binding), self.assertRaises(checkpoint.Refusal):
                self.adapt(replace(self.observation, binding=binding))
        other = replace(self.fixture.data, listing=replace(self.fixture.data.listing,
                        ref=replace(self.fixture.data.listing.ref, key="databases/trove-db-other/base/backup.info")))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, objects=self.observation.objects + (other,)))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, complete=False))

    def test_catalog_done_does_not_prove_base(self):
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, bases=()))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(payload=(self.fixture.data,), proof_payload=self.fixture.payload))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(payload=(), proof_payload=()))
        for status in ("STARTED", "FAILED", "WAITING_FOR_WALS"):
            with self.subTest(status=status), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(fields={"status": status}))

    def test_second_precision_archive_metadata_and_fractional_pg_completion(self):
        snapshot = self.fixture.observation(fields={"end_time": "2026-12-19 12:00:00.420+00:00"})
        observed = replace(snapshot, observed_at=NOW + timedelta(seconds=1))
        result = self.adapt(observed)
        self.assertEqual(result.archive.bases[0].completed_at, OBSERVED)
        target = checkpoint.DatabaseTarget("trove", SYSTEM, "trove-db", ID, 1, "mark", self.fixture.end,
                                           "schema-1", "18.7", "2.32.3")
        with self.assertRaisesRegex(checkpoint.Refusal, "Base completed after checkpoint cut"):
            checkpoint.database_inventory_digest(target, result.archive, result.objects, NOW + timedelta(milliseconds=500), OBSERVED)
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(fields={"end_time": "2026-12-19 12:00:01.420+00:00"}))

    def test_reject_invalid_catalog_geometry_and_physical_identity(self):
        for name, value in (("systemid", str(SYSTEM + 1)), ("xlog_segment_size", str(SIZE * 2)),
                            ("version", "180006"), ("timeline", "2"), ("begin_xlog", "0/100000000"),
                            ("end_offset", "0"), ("end_wal", wal_name(2, 2)), ("begin_wal", wal_name(1, 0)),
                            ("end_time", "2026-12-19 12:01:00+00:00"), ("end_time", "2026-12-19 11:59:00"),
                            ("backup_label", repr(self.fixture.label + "extra")), ("server_name", "trove-db"),
                            ("tablespaces", "[('other', 1234, '/somewhere')]"), ("parent_backup_id", ID)):
            with self.subTest(field=name), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(fields={name: value}))
        base = self.observation.bases[0]
        for change in ({"system_identifier": SYSTEM + 1}, {"end_lsn": self.fixture.end + 1},
                       {"backup_label": self.fixture.label.replace("START TIMELINE: 1", "START TIMELINE: 2")}):
            with self.subTest(change=change), self.assertRaises(checkpoint.Refusal):
                self.adapt(replace(self.observation, bases=(replace(base, **change),)))

    def test_reject_duplicate_fields_changed_body_and_checksum(self):
        info = self.observation.objects[0]
        duplicate = readback(f"base/{ID}/backup.info", info.body + b"status=DONE\n")
        changed = replace(info, body=info.body.replace(b"DONE", b"FAIL"))
        for row in (duplicate, changed, replace(info, body=None)):
            with self.subTest(row=row.listing.ref), self.assertRaises(checkpoint.Refusal):
                self.adapt(replace(self.observation, objects=(row, *self.observation.objects[1:])))
        base = self.observation.bases[0]
        altered = replace(base.members[-1], sha256="sha256:" + "a" * 64)
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, bases=(replace(base, members=base.members[:-1] + (altered,)),)))

    def test_only_fields_serialized_by_pinned_barman_are_accepted(self):
        # The pinned loader could assign backup_id directly to its slot and
        # subsequently use it to resolve another directory's payload.
        for name, value in (("backup_id", "20261219T100000"), ("backup_version", "1"),
                            ("filename", "/other"), ("future_field", "None")):
            with self.subTest(name=name), self.assertRaisesRegex(checkpoint.Refusal, "unsupported.*backup.info"):
                self.adapt(self.fixture.observation(fields={name: value}))

    def test_every_required_serialized_field_must_be_present(self):
        # The unnamed direct-cloud fixture omits only the pinned null-hidden
        # fields. Each required omission has coherent bytes and proof digests.
        self.assertEqual(set(self.fixture.fields), catalog.BACKUP_INFO_FIELDS - {"backup_name", "snapshots_info"})
        for name in self.fixture.fields:
            with self.subTest(name=name), self.assertRaisesRegex(checkpoint.Refusal, "Missing required backup.info field"):
                self.adapt(self.fixture.observation(omit=(name,)))

    def test_null_hidden_fields_may_be_absent(self):
        self.assertTrue(self.adapt().archive.bases[0].complete)
        named = self.fixture.observation(fields={"backup_name": "fixture-backup"})
        self.assertTrue(self.adapt(named).archive.bases[0].complete)

    def test_coherent_catalog_and_payload_label_must_identify_the_directory(self):
        original = f"LABEL: Barman backup cloud {ID}"
        for replacement in ("LABEL: Barman backup cloud 20261219T100000", f"LABEL: Barman backup trove-db {ID}",
                            original + "\n" + original, original + "\nLABEL: Barman backup cloud 20261219T100000", ""):
            label = self.fixture.label.replace(original, replacement)
            observation = self.fixture.observation(fields={"backup_label": repr(label)})
            base = replace(observation.bases[0], backup_label=label)
            with self.subTest(replacement=replacement), self.assertRaisesRegex(checkpoint.Refusal, "expected backup directory"):
                self.adapt(replace(observation, bases=(base,)))

    def test_reject_missing_middle_part_even_if_claimed_complete(self):
        missing = replace(readback(f"base/{ID}/data_0002.tar.gz", b"synthetic later part"), body=None)
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(payload=(self.fixture.data, missing)))

    def test_payload_must_belong_to_completed_backup_interval(self):
        for created in (NOW - timedelta(hours=2), OBSERVED + timedelta(seconds=1)):
            stale = replace(self.fixture.data, listing=replace(self.fixture.data.listing, last_modified=created))
            with self.subTest(created=created), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(payload=(stale, self.fixture.split)))

    def test_wal_needs_verified_full_bytes_and_correct_header(self):
        first, *rest = self.observation.wal
        for change in ({"decoded_size": SIZE - 1}, {"system_identifier": SYSTEM + 1}, {"segment_size": SIZE * 2},
                       {"page_address": 0}, {"header_timeline": 2},
                       {"version": replace(first.version, sha256="sha256:" + "a" * 64)}):
            with self.subTest(change=change), self.assertRaises(checkpoint.Refusal):
                self.adapt(replace(self.observation, wal=(replace(first, **change), *rest)))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, wal=tuple(rest)))
        missing_ref = first.version.ref
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(self.observation, wal=tuple(rest), objects=tuple(
                row for row in self.observation.objects if row.listing.ref != missing_ref)))

    def test_wal_wrong_hash_prefix_and_out_of_range_segment(self):
        for path in ("wals/0000000100000001/000000010000000000000001.gz",
                     "wals/0000000100000000/000000010000000000000100.gz"):
            with self.subTest(path=path), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(extras=(readback(path, b"invalid"),)))

    def test_history_repeats_ancestry_and_wal_forks_at_segment_boundaries(self):
        fork = 3 * SIZE
        second_fork = 4 * SIZE
        first = history(2, ((1, location(fork), "branch"),))
        second = history(4, ((1, location(fork), "branch"), (2, location(second_fork), "branch again")), compressed=False)
        extra_wal = (wal(2, 3), wal(4, 4))
        result = self.adapt(self.fixture.observation(extras=(first, second), extra_wal=extra_wal))
        self.assertEqual([(item.timeline, item.parent, item.fork_lsn) for item in result.archive.histories],
                         [(2, 1, fork), (4, 2, second_fork)])
        target = checkpoint.DatabaseTarget("trove", SYSTEM, "trove-db", ID, 4, "mark", second_fork + 64,
                                           "schema-1", "18.7", "2.32.3")
        self.assertRegex(checkpoint.database_inventory_digest(target, result.archive, result.objects, OBSERVED, OBSERVED),
                         r"^sha256:[0-9a-f]{64}$")
        for bad in (history(4, ((1, location(fork + 1), "branch"), (2, location(second_fork), "again"))),
                    history(4, ((1, location(fork), "branch"), (2, location(fork - 1), "again"))),
                    history(4, ((2, location(second_fork), "missing root"),))):
            with self.subTest(bad=bad.listing.ref), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(extras=(first, bad)))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(extras=(second,)))
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(self.fixture.observation(extras=(first,), extra_wal=(wal(2, 3, header_timeline=1),)))

    def test_mid_segment_fork_refuses_identical_parent_and_child_bytes(self):
        fork = 3 * SIZE + 64
        first = history(2, ((1, location(fork), "branch"),))
        stored = b"identical stored parent WAL bytes"
        parent = wal(1, 3, raw=stored)
        child = wal(2, 3, header_timeline=1, raw=stored)
        self.assertEqual(parent[1].version.sha256, child[1].version.sha256)
        with self.assertRaisesRegex(checkpoint.Refusal, "unverified timeline transition"):
            self.adapt(self.fixture.observation(extras=(first,), extra_wal=(parent, child)))
        # Later whole child segments remain identifiable. A target crossing the
        # unresolved fork still lacks the required child segment in the planner.
        result = self.adapt(self.fixture.observation(extras=(first,), extra_wal=(parent, wal(2, 4))))
        target = checkpoint.DatabaseTarget("trove", SYSTEM, "trove-db", ID, 2, "mark", 4 * SIZE + 64,
                                           "schema-1", "18.7", "2.32.3")
        with self.assertRaisesRegex(checkpoint.Refusal, "Missing WAL segment"):
            checkpoint.database_inventory_digest(target, result.archive, result.objects, OBSERVED, OBSERVED)

    def test_invalid_history_bytes_and_duplicate_encodings(self):
        good = history(2, ((1, "0/3000028", "branch"),))
        invalid = readback("wals/00000002.history.gz", b"not gzip")
        oversized = readback("wals/00000002.history.gz", gzip.compress(b"x" * (catalog.MAX_HISTORY_BYTES + 1)))
        uncompressed = history(2, ((1, "0/3000028", "branch"),), compressed=False)
        for extras in ((invalid,), (oversized,), (good, uncompressed)):
            with self.subTest(extras=len(extras)), self.assertRaises(checkpoint.Refusal):
                self.adapt(self.fixture.observation(extras=extras))

    def test_partial_wal_and_postgres_backup_history_are_residual_only(self):
        name = wal_name(1, 2)
        extras = tuple(readback(f"wals/{name[:16]}/{name}{suffix}.gz", b"auxiliary")
                       for suffix in (".partial", ".00000028.backup"))
        result = self.adapt(self.fixture.observation(extras=extras))
        self.assertEqual(set(result.auxiliary), {row.listing for row in extras})
        self.assertEqual(len(result.archive.wal), 2)
        self.assertFalse(set(row.ref for row in result.auxiliary) & set(row.ref for row in result.objects))
        missing_partial_counterpart = self.fixture.wal[-1][0].listing.ref
        observation = self.fixture.observation(extras=extras)
        with self.assertRaises(checkpoint.Refusal):
            self.adapt(replace(observation, objects=tuple(row for row in observation.objects
                                                         if row.listing.ref != missing_partial_counterpart),
                               wal=observation.wal[:-1]))

    def test_uncompressed_wal_length_and_duplicate_encodings(self):
        row, proof = self.fixture.wal[0]
        raw = readback(row.listing.ref.key.removeprefix(BINDING.prefix).removesuffix(".gz"), b"short")
        replacement = replace(proof, version=proof_of(raw))
        for observation in (self.fixture.observation(extra_wal=((raw, replacement),)),
                            replace(self.observation, objects=tuple(raw if item == row else item
                                                                   for item in self.observation.objects),
                                    wal=(replacement, *self.observation.wal[1:]))):
            with self.assertRaises(checkpoint.Refusal):
                self.adapt(observation)

    def test_latest_version_and_delete_marker_validation(self):
        data = self.fixture.data
        marker = catalog.Readback(replace(data.listing, ref=replace(data.listing.ref, version_id="marker"),
                                          delete_marker=True, size=None), None)
        old = replace(data, listing=replace(data.listing, latest=False))
        for rows in ((data, marker), (old, marker), (data, data), (old,)):
            with self.subTest(rows=len(rows)), self.assertRaises(checkpoint.Refusal):
                self.adapt(replace(self.observation, objects=tuple(row for row in self.observation.objects
                           if row.listing.ref != data.listing.ref) + rows))


class WalStreamTests(unittest.TestCase):
    size = 2**20
    binding = replace(BINDING, wal_segment_size=size)
    timeline = 3
    number = 4097

    def segment(self, **overrides):
        fields = dict(magic=0xD118, flags=2, timeline=self.timeline, address=self.number * self.size,
                      remaining=0, system=SYSTEM, segment_size=self.size, block_size=8192)
        fields.update(overrides)
        header = struct.pack("<HHIQI4xQII", *fields.values())
        return header + bytes(self.size - len(header))

    def readback(self, raw, compressed=True):
        name = wal_name(self.timeline, self.number, self.size)
        return replace(readback(f"wals/{name[:16]}/{name}" + (".gz" if compressed else ""), raw), body=None)

    def test_raw_and_gzip_streams_bind_exact_header_and_version(self):
        class ShortReads(BytesIO):
            def read(self, size=-1):
                if not 0 < size <= 64 * 1024:
                    raise AssertionError("Unbounded read")
                return super().read(min(size, 17))

        decoded = self.segment()
        for compressed, raw in ((False, decoded), (True, gzip.compress(decoded, mtime=0))):
            with self.subTest(compressed=compressed):
                row = self.readback(raw, compressed)
                proof = catalog.verify_wal_stream(self.binding, row, ShortReads(raw))
                self.assertEqual(proof, catalog.WalVerification(proof_of(row), self.size, SYSTEM, self.size,
                                                               self.number * self.size, self.timeline))

    def test_rejects_each_wrong_header_even_with_matching_stored_checksum(self):
        for field, value in (("magic", 0xD117), ("flags", 0), ("flags", 18), ("timeline", 2),
                             ("address", 0), ("system", SYSTEM + 1), ("segment_size", self.size * 2),
                             ("block_size", 4096)):
            with self.subTest(field=field, value=value), self.assertRaises(checkpoint.Refusal):
                raw = gzip.compress(self.segment(**{field: value}), mtime=0)
                catalog.verify_wal_stream(self.binding, self.readback(raw), BytesIO(raw))

    def test_rejects_incomplete_extra_and_corrupt_compressed_data(self):
        decoded = self.segment()
        compressed = gzip.compress(decoded, mtime=0)
        bad_crc = bytearray(compressed)
        bad_crc[-8] ^= 1
        for raw in (compressed[:-1], bytes(bad_crc), compressed + b"\0", compressed + compressed,
                    gzip.compress(decoded[:-1], mtime=0), gzip.compress(decoded + b"\0", mtime=0)):
            with self.subTest(size=len(raw)), self.assertRaises(checkpoint.Refusal):
                catalog.verify_wal_stream(self.binding, self.readback(raw), BytesIO(raw))

    def test_rejects_readback_mismatch_and_wrong_archive_identity(self):
        raw = self.segment()
        row = self.readback(raw, False)
        name = row.listing.ref.key
        invalid_rows = (
            replace(row, content=replace(row.content, sha256="sha256:" + "1" * 64)),
            replace(row, listing=replace(row.listing, latest=False)),
            replace(row, listing=replace(row.listing, ref=replace(row.listing.ref, version_id="null"))),
            replace(row, listing=replace(row.listing, ref=replace(row.listing.ref, key=name + ".partial"))),
            replace(row, listing=replace(row.listing, ref=replace(row.listing.ref, bucket="foreign"))),
        )
        for invalid in invalid_rows:
            with self.subTest(ref=invalid.listing.ref), self.assertRaises(checkpoint.Refusal):
                catalog.verify_wal_stream(self.binding, invalid, BytesIO(raw))
        with self.assertRaises(checkpoint.Refusal):
            catalog.verify_wal_stream(self.binding, row, BytesIO(raw[:-1]))
        with self.assertRaises(checkpoint.Refusal):
            catalog.verify_wal_stream(self.binding, row, BytesIO(raw + b"\0"))


if __name__ == "__main__":
    unittest.main()
