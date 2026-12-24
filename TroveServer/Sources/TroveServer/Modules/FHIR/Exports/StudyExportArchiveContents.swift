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
