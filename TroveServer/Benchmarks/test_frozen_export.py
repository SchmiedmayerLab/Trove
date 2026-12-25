# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT
import hashlib
import io
import json
import tarfile
import unittest
import uuid

from frozen_export import verify_download


MEMBERS = [
    ("data/Observation/part-1-1.ndjson", b'{"id":"one"}\n'),
    ("clinical-membership.ndjson", b'{"resource":"Observation/one","isCurrent":true}\n'),
    ("omission-counts.ndjson", b""),
    ("codebook.json", b"{}"),
]
RECEIPTS = [{"path": path, "byteCount": len(body), "sha256": hashlib.sha256(body).hexdigest()} for path, body in MEMBERS]


def frozen_archive(capture, receipts=RECEIPTS, members=MEMBERS):
    stream = io.BytesIO()
    manifest = json.dumps({"formatVersion": 1, "capture": capture, "files": receipts}).encode()
    with tarfile.open(fileobj=stream, mode="w", format=tarfile.PAX_FORMAT) as writer:
        for path, body in [*members, ("manifest.json", manifest)]:
            entry = tarfile.TarInfo(path)
            entry.size = len(body)
            writer.addfile(entry, io.BytesIO(body))
        meaningful_bytes = writer.offset
    return stream.getvalue()[:meaningful_bytes + 2 * tarfile.BLOCKSIZE]


class FrozenExportTests(unittest.TestCase):
    def setUp(self):
        self.capture = {"id": str(uuid.uuid4()), "studyId": str(uuid.uuid4())}
        self.members, self.receipts = MEMBERS, RECEIPTS

    def archive(self, receipts, members=None):
        return frozen_archive(self.capture, receipts, self.members if members is None else members)

    def verify(self, data):
        summary = {**self.capture, "byteCount": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        verify_download(io.BytesIO(data), summary)

    def test_matches_receipts_to_exact_tar_members(self):
        data = self.archive(self.receipts)
        self.verify(data)
        with self.assertRaisesRegex(ValueError, "summary"):
            verify_download(io.BytesIO(data), {**self.capture, "byteCount": len(data), "sha256": "0" * 64})

    def test_rejects_wrong_receipt_size_hash_order_and_count(self):
        first, *remaining = self.receipts
        for receipts in ([{**first, "byteCount": 0}, *remaining], [{**first, "sha256": "0" * 64}, *remaining],
                         self.receipts[::-1], self.receipts[:-1], [*self.receipts, first]):
            with self.subTest(receipts=receipts), self.assertRaises(ValueError):
                self.verify(self.archive(receipts))

    def test_rejects_trailing_or_truncated_data_and_duplicate_membership(self):
        data = self.archive(self.receipts)
        duplicate = self.archive(self.receipts, [*self.members[:2], self.members[1], *self.members[2:]])
        omissions = self.archive(self.receipts, [*self.members[:3], self.members[2], self.members[3]])
        for invalid in (data[:-1], data + b"\n", duplicate, omissions):
            with self.assertRaises(ValueError):
                self.verify(invalid)

    def test_requires_clinical_membership_and_omission_counts_even_when_the_remaining_receipts_match(self):
        for missing, name in ((1, "clinical-membership"), (2, "omission-counts")):
            kept = [index for index in range(len(self.members)) if index != missing]
            data = self.archive([self.receipts[index] for index in kept], [self.members[index] for index in kept])
            with self.subTest(missing=name), self.assertRaisesRegex(ValueError, f"missing {name}"):
                self.verify(data)
