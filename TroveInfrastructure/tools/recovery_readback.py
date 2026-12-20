# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Read exact immutable backup versions from a verified operator inventory.

Keep payloads streamed in memory. The caller supplies the read-only S3 client
of the verified provisioning session and holds the required archive exclusion.
Listing and readback are observations; neither attests upload completeness.
"""

from contextlib import contextmanager
import hashlib
import re
from types import MappingProxyType

import recovery_catalog as catalog
import recovery_checkpoint as checkpoint
from recovery_inventory import BackupInventory, VersionObservation


MAX_OBJECT_BYTES = 64 * 1024**3
MAX_RETAINED_CONTROL_BYTES = 64 * 1024**2
CHUNK = catalog.STREAM_CHUNK_BYTES
_require = checkpoint._require


@contextmanager
def exact_version_stream(client, owner: str, row: VersionObservation):
    _require(row.delete_marker is False and type(row.size) is int and 0 < row.size <= MAX_OBJECT_BYTES,
             "Object version cannot be read")
    body = None
    try:
        result = client.get_object(Bucket=row.ref.bucket, Key=row.ref.key,
                                   VersionId=row.ref.version_id, ExpectedBucketOwner=owner)
        body = result["Body"]
        _require(result["VersionId"] == row.ref.version_id and type(result["ContentLength"]) is int
                 and result["ContentLength"] == row.size and result["LastModified"] == row.last_modified
                 and result.get("DeleteMarker", False) is False,
                 "Object version identity or length differs from inventory")
        metadata = result.get("Metadata", {})
        missing_meta = result.get("MissingMeta", 0)
        _require(type(missing_meta) is int and missing_meta == 0, "Incomplete object metadata")
        _require(type(metadata) is dict and all(type(k) is str and type(v) is str for k, v in metadata.items()),
                 "Invalid object metadata")
        content_type = result.get("ContentType")
        _require(type(content_type) is str and bool(content_type), "Missing object content type")
        yield body, content_type, tuple(checkpoint.Metadata(k, v) for k, v in sorted(metadata.items()))
    except Exception:
        raise checkpoint.Refusal("Could not verify exact object version") from None
    finally:
        if body is not None:
            try:
                body.close()
            except Exception:
                raise checkpoint.Refusal("Could not close exact object version") from None


class ArchiveVersionReader:
    def __init__(self, inventory: BackupInventory, binding: catalog.ArchiveBinding, client):
        _require(inventory.bucket == binding.bucket and re.fullmatch(r"[0-9]{12}", inventory.account) is not None
                 and inventory.bucket.startswith(f"trove-{inventory.environment}-backups-"),
                 "Backup inventory belongs to another environment")
        _require(binding.prefix == f"databases/{binding.server_name}/" and binding.prefix.endswith("/"),
                 "Invalid bound archive prefix")
        _require(not any(upload.key.startswith(binding.prefix) for upload in inventory.uploads),
                 "Archive has an incomplete multipart upload")
        self.client = client
        self.owner = inventory.account
        self.binding = binding
        self._inventory_digest = checkpoint.digest(inventory)
        versions = {}
        for row in inventory.versions:
            if not row.ref.key.startswith(binding.prefix):
                continue
            checkpoint._object_ref(row.ref)
            _require(row.ref.bucket == binding.bucket and row.ref not in versions,
                     "Duplicate or foreign archive version")
            catalog._classify(row.ref.key[len(binding.prefix):], binding.wal_segment_size)
            versions[row.ref] = row
            _require(len(versions) <= catalog.MAX_VERSIONS, "Oversized archive version inventory")
        self._versions = MappingProxyType(versions)

    @property
    def inventory_digest(self):
        return self._inventory_digest

    @property
    def versions(self):
        return self._versions

    def readbacks(self) -> tuple[catalog.Readback, ...]:
        rows = []
        retained_total = 0
        for row in sorted(self.versions.values(), key=lambda item: item.ref):
            if row.delete_marker:
                rows.append(catalog.Readback(row, None))
                continue
            kind, _, _ = catalog._classify(row.ref.key[len(self.binding.prefix):], self.binding.wal_segment_size)
            keep = row.latest and (kind == "history" or row.ref.key.endswith("/backup.info"))
            if keep:
                limit = catalog.MAX_HISTORY_BYTES if kind == "history" else catalog.MAX_CONTROL_BYTES
                _require(type(row.size) is int and 0 < row.size <= limit, "Oversized archive control object")
                retained_total += row.size
                _require(retained_total <= MAX_RETAINED_CONTROL_BYTES, "Oversized aggregate archive control inventory")
            stored = 0
            sha = hashlib.sha256()
            retained = bytearray()
            with exact_version_stream(self.client, self.owner, row) as (body, content_type, metadata):
                while True:
                    part = body.read(min(CHUNK, row.size - stored + 1))
                    _require(type(part) is bytes and len(part) <= CHUNK, "Invalid archive stream chunk")
                    if not part:
                        break
                    stored += len(part)
                    _require(stored <= row.size, "Archive payload exceeds observed length")
                    sha.update(part)
                    if keep:
                        retained.extend(part)
                _require(stored == row.size, "Incomplete archive version")
                content = checkpoint.Content(stored, "sha256:" + sha.hexdigest(), content_type, metadata)
                checkpoint._content(content)
            rows.append(catalog.Readback(row, content, bytes(retained) if keep else None))
        return tuple(rows)

    @contextmanager
    def open_version(self, readback: catalog.Readback):
        """Open only the exact readback version; the physical reader verifies its digest and length."""
        row = readback.listing
        _require(self.versions.get(row.ref) == row and readback.content is not None,
                 "Archive version was not independently inventoried")
        with exact_version_stream(self.client, self.owner, row) as (body, content_type, metadata):
            _require(readback.content.size == row.size and readback.content.content_type == content_type
                     and readback.content.metadata == metadata, "Archive metadata changed before physical verification")
            yield body
