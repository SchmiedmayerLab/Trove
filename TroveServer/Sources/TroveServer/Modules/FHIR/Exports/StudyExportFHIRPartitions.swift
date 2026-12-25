// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import ModelsR4


/// Writes one active part per R4 resource type. The byte target rolls a part after
/// complete records and does not limit a record, resource type or whole archive.
struct StudyExportFHIRPartitions: ~Copyable {
    private struct Part {
        let file: FileHandle
        var byteCount: UInt64 = 0
    }

    private let partTarget: UInt64
    private var active: [ResourceType: Part] = [:]
    private var written: [ResourceType: UInt64] = [:]

    init(partTarget: UInt64 = 8 * 1_024 * 1_024) {
        self.partTarget = partTarget
    }

    /// Appends one resource line. `write` must deliver exactly `byteCount` bytes.
    nonisolated(nonsending) mutating func append(
        byteCount: Int,
        type: ResourceType,
        to archive: inout StudyExportArchiveContents,
        write: ((Data) throws -> Void) async throws -> Void
    ) async throws {
        try _Concurrency.Task.checkCancellation()
        guard byteCount > 0 else { throw StudyExportArchiveWriter.Failure.invalidNDJSONLine }
        let bytes = UInt64(byteCount) + 1
        if let previous = active[type],
           previous.byteCount >= partTarget || bytes > partTarget - previous.byteCount {
            try await flush(type, to: &archive)
        }
        var part = try active[type] ?? Part(file: StudyExportArchiveContents.openSpool())
        // Register the part first so its file closes with this writer if the line fails.
        active[type] = part
        let file = part.file
        var written = 0
        try await write { chunk in
            try file.write(contentsOf: chunk)
            written += chunk.count
        }
        guard written == byteCount else { throw StudyExportArchiveWriter.Failure.invalidNDJSONLine }
        try file.write(contentsOf: Data([0x0A]))
        part.byteCount += bytes
        active[type] = part
    }

    nonisolated(nonsending) mutating func finish(to archive: inout StudyExportArchiveContents) async throws {
        for type in active.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            try await flush(type, to: &archive)
        }
    }

    nonisolated(nonsending) private mutating func flush(_ type: ResourceType, to archive: inout StudyExportArchiveContents) async throws {
        guard let part = active.removeValue(forKey: type) else {
            return
        }
        defer { try? part.file.close() }
        let (index, overflow) = written[type, default: 0].addingReportingOverflow(1)
        guard !overflow else { throw StudyExportArchiveWriter.Failure.archiveSizeOverflow }
        try part.file.seek(toOffset: 0)
        try await archive.append(.ndjson(type: type.rawValue, part: index), byteCount: part.byteCount) { maximum in
            try part.file.read(upToCount: maximum) ?? Data()
        }
        written[type] = index
    }

    deinit {
        for part in active.values {
            try? part.file.close()
        }
    }
}
