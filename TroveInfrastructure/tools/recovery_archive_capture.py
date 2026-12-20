# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Produce a qualified archive catalog from independent completion receipts.

The caller must establish the archive's environment, generation and server
identity, hold exclusion while inventory and verification execute, and supply
each base's independent finalization and stop-LSN receipt. This read-only
composition does not publish a recovery checkpoint or establish replay.
"""

from datetime import datetime
from dataclasses import dataclass

import recovery_base as base
import recovery_catalog as catalog
import recovery_checkpoint as checkpoint
from recovery_readback import ArchiveVersionReader


@dataclass(frozen=True)
class ArchiveInventoryReceipt:
    """Independent exhaustive listing receipt under an established archive exclusion.

    The trusted inventory collector attests the whole-bucket digest and the
    archive identity, including the exclusion used to reconcile every page.
    The reader cannot generate this receipt from a caller's partial list.
    """

    binding: catalog.ArchiveBinding
    inventory_digest: str
    exclusion_id: str
    observed_at: datetime
    active: bool


class _PartStream:
    """Adapt a version reader's managed context to the base reader's closeable stream."""

    def __init__(self, context):
        self.context = context
        self.stream = context.__enter__()

    def read(self, size: int) -> bytes:
        return self.stream.read(size)

    def close(self) -> None:
        self.context.__exit__(None, None, None)


def qualify_archive(reader: ArchiveVersionReader, completions: tuple[base.BaseCompletion, ...], *,
                    inventory_receipt: ArchiveInventoryReceipt, verify_control) -> catalog.Catalog:
    """Read and physically verify the complete current archive under caller-held exclusion."""
    checkpoint._require(type(completions) is tuple and len(completions) <= catalog.MAX_VERSIONS,
                        "Invalid independent base receipt inventory")
    checkpoint._record(inventory_receipt, ArchiveInventoryReceipt)
    checkpoint._time(inventory_receipt.observed_at)
    checkpoint._boolean(inventory_receipt.active)
    checkpoint._text(inventory_receipt.exclusion_id)
    checkpoint._digest(inventory_receipt.inventory_digest)
    checkpoint._require(inventory_receipt.binding == reader.binding and
                        inventory_receipt.inventory_digest == reader.inventory_digest,
                        "Independent exhaustive archive inventory receipt differs")
    checkpoint._require(callable(verify_control), "Missing trusted control reader")
    for completion in completions:
        checkpoint._record(completion, base.BaseCompletion)

    readbacks = reader.readbacks()
    rows = checkpoint._unique(readbacks, catalog.Readback, lambda row: row.listing.ref)
    receipts = checkpoint._unique(completions, base.BaseCompletion, lambda receipt: receipt.info.ref)
    binding = reader.binding
    current = [row for row in readbacks if row.listing.latest and not row.listing.delete_marker]
    current_info = {row.listing.ref for row in current if row.listing.ref.key.endswith("/backup.info")}
    checkpoint._require(set(receipts) == current_info, "Missing or extraneous independent base receipt")

    bases = []
    for ref in sorted(receipts):
        completion = receipts[ref]
        members = (completion.info, *completion.parts)
        checkpoint._require(all(member.ref in rows for member in members), "Missing independently attested base member")
        bases.append(base.verify_base_streams(binding, completion, tuple(rows[member.ref] for member in members),
                                              open_part=lambda ref: _PartStream(reader.open_version(rows[ref])),
                                              verify_control=verify_control))

    wal = []
    for row in current:
        relative = row.listing.ref.key[len(binding.prefix):]
        kind, _, _ = catalog._classify(relative, binding.wal_segment_size)
        if kind == "wal":
            with reader.open_version(row) as stream:
                wal.append(catalog.verify_wal_stream(binding, row, stream))

    return catalog.adapt_archive(binding, catalog.ArchiveObservation(
        binding, inventory_receipt.observed_at, True, inventory_receipt.active, readbacks, tuple(bases), tuple(wal)))
