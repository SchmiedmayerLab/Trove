// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Writes file receipts to a private spool so a manifest can describe any number of members.
struct StudyExportArchiveContents: ~Copyable {
    private let manifest: FileHandle
    private let encoder: JSONEncoder
    private var writer: StudyExportArchiveWriter
    private var hasFiles = false
    private var isOpen = true

    /// The capture source supplies one complete encoded JSON value in bounded chunks.
    init(capture: StudyExportArchiveWriter.Source, write: @escaping StudyExportArchiveWriter.Sink) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifest = try Self.openSpool()
        do {
            try manifest.write(contentsOf: Data(#"{"formatVersion":1,"capture":"#.utf8))
            var wroteCapture = false
            while true {
                try Task.checkCancellation()
                let part = try await capture(StudyExportArchiveWriter.chunkSize)
                guard !part.isEmpty else { break }
                guard part.count <= StudyExportArchiveWriter.chunkSize else {
                    throw StudyExportArchiveWriter.Failure.sourceExceededReadSize
                }
                try manifest.write(contentsOf: part)
                wroteCapture = true
            }
            guard wroteCapture else { throw StudyExportArchiveWriter.Failure.unexpectedEndOfSource }
            try manifest.write(contentsOf: Data(#","files":["#.utf8))
        } catch {
            try? manifest.close()
            throw error
        }
        self.manifest = manifest
        self.encoder = encoder
        self.writer = StudyExportArchiveWriter(write: write)
    }

    static func openSpool() throws -> FileHandle {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "study-export-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(component: "spool", directoryHint: .notDirectory)
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forUpdating: url)
        // Unlink before writing. The OS closes the anonymous file even if this worker crashes.
        do {
            try FileManager.default.removeItem(at: url)
            return handle
        } catch {
            try? handle.close()
            throw error
        }
    }

    nonisolated(nonsending) mutating func append(
        _ member: StudyExportArchiveWriter.Member,
        byteCount: UInt64,
        read: StudyExportArchiveWriter.Source
    ) async throws {
        guard isOpen else { throw StudyExportArchiveWriter.Failure.invalidState }
        isOpen = false
        let receipt = try await writer.append(member, byteCount: byteCount, read: read)
        let entry = try encoder.encode(receipt)
        if hasFiles {
            try manifest.write(contentsOf: Data([0x2C]))
        }
        try manifest.write(contentsOf: entry)
        hasFiles = true
        isOpen = true
    }

    /// Spools one partition to obtain its exact tar header length. The caller supplies
    /// one encoded resource at a time in stable order. An empty partition has no entry.
    nonisolated(nonsending) mutating func appendNDJSON(
        _ member: StudyExportArchiveWriter.Member,
        next: () async throws -> Data?
    ) async throws {
        switch member {
        case .ndjson, .measurementNDJSON, .clinicalMembership, .omissionCounts:
            break
        case .definition, .codebook:
            throw StudyExportArchiveWriter.Failure.invalidPath
        }
        guard isOpen else { throw StudyExportArchiveWriter.Failure.invalidState }
        let part = try Self.openSpool()
        defer { try? part.close() }
        isOpen = false
        while let line = try await next() {
            try Task.checkCancellation()
            guard !line.isEmpty, !line.contains(0x0A), !line.contains(0x0D) else {
                throw StudyExportArchiveWriter.Failure.invalidNDJSONLine
            }
            try part.write(contentsOf: line)
            try part.write(contentsOf: Data([0x0A]))
        }
        let byteCount = try part.offset()
        try part.seek(toOffset: 0)
        isOpen = true
        if byteCount > 0 {
            try await append(member, byteCount: byteCount) { maximum in
                try part.read(upToCount: maximum) ?? Data()
            }
        }
    }

    nonisolated(nonsending) mutating func finish(
        codebookByteCount: UInt64, readCodebook: StudyExportArchiveWriter.Source
    ) async throws -> StudyExportArchiveWriter.Receipt {
        try await append(.codebook, byteCount: codebookByteCount, read: readCodebook)
        isOpen = false
        let manifest = manifest
        try manifest.write(contentsOf: Data("]}\n".utf8))
        let byteCount = try manifest.offset()
        try manifest.seek(toOffset: 0)
        return try await writer.finish(manifestByteCount: byteCount) { maximum in
            try manifest.read(upToCount: maximum) ?? Data()
        }
    }

    deinit {
        try? manifest.close()
    }
}
