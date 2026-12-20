# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

from dataclasses import replace
import gzip
import hashlib
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import recovery_catalog as catalog  # noqa: E402
from recovery_archive_capture import ArchiveInventoryReceipt, qualify_archive  # noqa: E402
from recovery_base import BaseCompletion, VerifiedControl  # noqa: E402
from recovery_checkpoint import ObjectRef, Refusal, digest  # noqa: E402
from recovery_inventory import BackupInventory, VersionObservation  # noqa: E402
from recovery_readback import ArchiveVersionReader  # noqa: E402
from test_recovery_base import archive, CONTROL  # noqa: E402
from test_recovery_catalog import Fixture, ID, NOW, OBSERVED, SYSTEM, wal_name  # noqa: E402
from test_recovery_readback import BUCKET, SyntheticClient  # noqa: E402


class ArchiveCaptureTests(unittest.TestCase):
    def setUp(self):
        size = 2**20
        fixture = Fixture(size=size, start=size + 40, end=2 * size + 128)
        self.binding = replace(fixture.binding, bucket=BUCKET)
        self.client = SyntheticClient()
        self.rows = []

        def add(relative, payload):
            ref = ObjectRef(BUCKET, self.binding.prefix + relative, "version")
            row = VersionObservation(ref, NOW, True, False, len(payload))
            self.rows.append(row)
            self.client.objects[ref.key, ref.version_id] = (row, payload)
            return catalog.VerifiedVersion(ref, "sha256:" + hashlib.sha256(payload).hexdigest())

        info = add(f"base/{ID}/backup.info", fixture.observation().objects[0].body)
        part = add(f"base/{ID}/data.tar.gz", gzip.compress(archive(
            ("PG_VERSION", b"18\n"), ("global/pg_control", CONTROL), ("backup_label", fixture.label.encode())), mtime=0))
        self.completion = BaseCompletion(info, (part,), 180007, fixture.end)
        for number in (1, 2):
            name = wal_name(1, number, size)
            header = struct.pack("<HHIQI4xQII", 0xD118, 2, 1, number * size, 0, SYSTEM, size, 8192)
            add(f"wals/{name[:16]}/{name}.gz", gzip.compress(header + bytes(size - len(header)), mtime=0))

    def inventory(self):
        return BackupInventory("dev", "111122223333", "us-west-2", BUCKET, tuple(self.rows), ())

    def reader(self):
        return ArchiveVersionReader(self.inventory(), self.binding, self.client)

    def receipt(self):
        return ArchiveInventoryReceipt(self.binding, digest(self.inventory()), "synthetic-exclusion", OBSERVED, False)

    def control(self, raw):
        self.assertEqual(raw, CONTROL)
        return VerifiedControl("sha256:" + hashlib.sha256(raw).hexdigest(), SYSTEM, self.binding.wal_segment_size)

    def test_complete_archive_combines_independent_receipt_and_physical_reads(self):
        qualified = qualify_archive(self.reader(), (self.completion,), inventory_receipt=self.receipt(), verify_control=self.control)
        self.assertEqual(qualified.archive.bases[0].base_id, ID)
        self.assertEqual(len(qualified.objects), 4)
        self.assertEqual(len(self.client.requests), 7)  # Initial reads plus a second physical read of each payload.
        self.assertTrue(all(stream.closed for stream in self.client.streams))

    def test_no_catalog_without_the_independent_receipt_or_verified_payload(self):
        for completions in ((), (replace(self.completion, parts=()),)):
            with self.subTest(completions=completions), self.assertRaises(Refusal):
                qualify_archive(self.reader(), completions, inventory_receipt=self.receipt(), verify_control=self.control)
        self.assertTrue(all(stream.closed for stream in self.client.streams))

    def test_partial_inventory_refused_before_any_read(self):
        receipt = self.receipt()
        self.rows.pop()
        with self.assertRaisesRegex(Refusal, "inventory receipt differs"):
            qualify_archive(self.reader(), (self.completion,), inventory_receipt=receipt, verify_control=self.control)
        self.assertEqual(self.client.requests, [])

    def test_verified_inventory_cannot_be_truncated_after_construction(self):
        reader = self.reader()
        with self.assertRaises(TypeError):
            del reader.versions[self.rows[-1].ref]
        with self.assertRaises(AttributeError):
            reader.versions = {}
        qualified = qualify_archive(reader, (self.completion,), inventory_receipt=self.receipt(), verify_control=self.control)
        self.assertEqual(len(qualified.objects), 4)
