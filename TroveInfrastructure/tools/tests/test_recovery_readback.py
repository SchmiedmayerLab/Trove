# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

from dataclasses import replace
import hashlib
from io import BytesIO
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from recovery_checkpoint import ObjectRef, Refusal  # noqa: E402
from recovery_inventory import BackupInventory, MultipartUpload, VersionObservation  # noqa: E402
from recovery_readback import ArchiveVersionReader  # noqa: E402
from test_recovery_catalog import BINDING, ID, NOW  # noqa: E402


BUCKET = "trove-dev-backups-fixture"
BINDING = replace(BINDING, bucket=BUCKET)


class SyntheticClient:
    def __init__(self):
        self.objects = {}
        self.requests = []
        self.streams = []
        self.override = {}

    def get_object(self, **request):
        self.requests.append(request)
        row, raw = self.objects[request["Key"], request["VersionId"]]
        stream = BytesIO(raw)
        self.streams.append(stream)
        return {"Body": stream, "VersionId": row.ref.version_id, "ContentLength": len(raw),
                "LastModified": row.last_modified, "ContentType": "application/octet-stream",
                "Metadata": {"fixture": "synthetic"}} | self.override


class ReadbackTests(unittest.TestCase):
    def setUp(self):
        self.client = SyntheticClient()

    def row(self, suffix, raw, version="current", latest=True, delete_marker=False):
        ref = ObjectRef(BUCKET, BINDING.prefix + suffix, version)
        row = VersionObservation(ref, NOW, latest, delete_marker, None if delete_marker else len(raw))
        self.client.objects[ref.key, version] = (row, raw)
        return row

    def reader(self, rows, uploads=()):
        inventory = BackupInventory("dev", "111122223333", "us-west-2", BUCKET, tuple(rows), uploads)
        return ArchiveVersionReader(inventory, BINDING, self.client)

    def test_exact_versions_stream_hashes_only_current_control_objects_retained(self):
        old = self.row(f"base/{ID}/backup.info", b"old", "older", False)
        current = self.row(f"base/{ID}/backup.info", b"current")
        part = self.row(f"base/{ID}/data.tar.gz", b"part")
        marker = self.row("wals/00000002.history", b"", delete_marker=True)
        reader = self.reader((old, current, part, marker))
        readbacks = {item.listing.ref: item for item in reader.readbacks()}
        self.assertEqual(readbacks[current.ref].body, b"current")
        self.assertEqual(readbacks[part.ref].content.sha256, "sha256:" + hashlib.sha256(b"part").hexdigest())
        self.assertIsNone(readbacks[old.ref].body)
        self.assertIsNone(readbacks[part.ref].body)
        self.assertIsNone(readbacks[marker.ref].content)
        self.assertEqual(len(self.client.requests), 3)
        self.assertTrue(all(request["ExpectedBucketOwner"] == "111122223333" and request["Bucket"] == BUCKET
                            for request in self.client.requests))
        with reader.open_version(readbacks[part.ref]) as body:
            self.assertEqual(body.read(), b"part")
        self.assertTrue(all(stream.closed for stream in self.client.streams))

    def test_version_identity_length_and_metadata_refused(self):
        row = self.row(f"base/{ID}/data.tar.gz", b"part")
        reader = self.reader((row,))
        for change in ({"VersionId": "other"}, {"ContentLength": 99}, {"LastModified": None},
                       {"DeleteMarker": True}, {"Metadata": {"Private": "PRIVATE"}}, {"MissingMeta": 1}):
            self.client.override = change
            with self.subTest(change=change), self.assertRaises(Refusal) as error:
                reader.readbacks()
            self.assertNotIn("PRIVATE", str(error.exception))
            self.assertTrue(self.client.streams[-1].closed)
        self.client.override = {}
        observed = reader.readbacks()[0]
        self.client.override = {"Metadata": {"fixture": "changed"}}
        with self.assertRaises(Refusal):
            with reader.open_version(observed):
                self.fail("Mismatched metadata reached the physical reader")
        self.client.override = {"MissingMeta": 1}
        with self.assertRaises(Refusal):
            with reader.open_version(observed):
                self.fail("Incomplete metadata reached the physical reader")
        self.assertTrue(self.client.streams[-1].closed)

    def test_aggregate_current_control_limit_is_checked_before_open(self):
        first = self.row(f"base/{ID}/backup.info", b"1234")
        second = self.row("wals/00000002.history", b"1234")
        with patch("recovery_readback.MAX_RETAINED_CONTROL_BYTES", 7), self.assertRaises(Refusal):
            self.reader((first, second)).readbacks()
        self.assertEqual(len(self.client.requests), 1)
        self.assertTrue(self.client.streams[-1].closed)

    def test_incomplete_and_excess_bytes_refused(self):
        row = self.row(f"base/{ID}/data.tar.gz", b"part")
        reader = self.reader((row,))
        for raw in (b"x", b"extended"):
            self.client.override = {"Body": BytesIO(raw)}
            with self.assertRaises(Refusal):
                reader.readbacks()
            self.assertTrue(self.client.override["Body"].closed)

    def test_wrong_scope_duplicate_and_unfinished_upload_refused(self):
        row = self.row(f"base/{ID}/data.tar.gz", b"part")
        with self.assertRaises(Refusal):
            self.reader((row, row))
        with self.assertRaises(Refusal):
            self.reader((replace(row, ref=replace(row.ref, bucket="foreign")),))
        with self.assertRaises(Refusal):
            self.reader((row,), (MultipartUpload(row.ref.key, "upload", NOW),))
        self.assertEqual(self.client.requests, [])
