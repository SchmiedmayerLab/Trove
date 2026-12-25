// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import OpenAPIRuntime


#if canImport(Darwin)
import Darwin


#else
import Glibc


#endif


enum ExportArchiveOutput {
    static func write(
        _ body: HTTPBody, size: Int, checksum: String, in directory: URL, writeChunk: (Data) throws -> Void
    ) async throws {
        if case let .known(length) = body.length, length != Int64(size) {
            throw CLIError.requestFailed
        }
        let spool = try openSpool(in: directory)
        defer { try? spool.close() }
        var remaining = size
        var digest = SHA256()
        for try await chunk in body {
            try Task.checkCancellation()
            guard chunk.count <= remaining else {
                throw CLIError.requestFailed
            }
            let bytes = Data(chunk)
            try write(bytes, to: spool)
            digest.update(data: bytes)
            remaining -= bytes.count
        }
        guard remaining == 0, digest.finalize().map({ String(format: "%02x", $0) }).joined() == checksum else {
            throw CLIError.requestFailed
        }
        var chunk: Data?
        do {
            try spool.seek(toOffset: 0)
            chunk = try spool.read(upToCount: 64 * 1024)
        } catch {
            throw CLIError.exportOutputFailed
        }

        // Once the first write can change stdout, finish the copy even if the task is cancelled.
        try Task.checkCancellation()
        do {
            while let bytes = chunk, !bytes.isEmpty {
                try writeChunk(bytes)
                chunk = try spool.read(upToCount: 64 * 1024)
            }
        } catch {
            throw CLIError.exportPublicationFailed
        }
    }

    private static func write(_ bytes: Data, to spool: FileHandle) throws {
        do {
            try spool.write(contentsOf: bytes)
        } catch {
            throw CLIError.exportOutputFailed
        }
    }

    private static func openSpool(in directory: URL) throws -> FileHandle {
        let path = directory.appendingPathComponent(".trove-export-\(UUID().uuidString)").path
        let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw CLIError.exportOutputFailed
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Remove the name before writing clinical bytes so a crash cannot leave a named archive.
        guard unlink(path) == 0 else {
            throw CLIError.exportOutputFailed
        }
        var metadata = stat()
        #if canImport(Darwin)
        // Inherited Darwin ACLs can grant access beyond the owner-only mode.
        guard let security = filesec_init() else {
            throw CLIError.exportOutputFailed
        }
        defer { filesec_free(security) }
        var hasACL: Int32 = 1
        guard fstatx_np(descriptor, &metadata, security) == 0,
              filesec_query_property(security, FILESEC_ACL, &hasACL) == 0, hasACL == 0 else {
            throw CLIError.exportOutputFailed
        }
        #else
        guard fstat(descriptor, &metadata) == 0 else {
            throw CLIError.exportOutputFailed
        }
        #endif
        guard metadata.st_nlink == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0 else {
            throw CLIError.exportOutputFailed
        }
        return handle
    }
}
