// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import OpenAPIRuntime


/// Wrap the verified segment stream. Keep the final segment until the whole-file
/// digest matches and the initiating browser has authorized completion.
struct StudyExportBrowserBody: AsyncSequence, Sendable {
    typealias Element = HTTPBody.ByteChunk

    struct AsyncIterator: AsyncIteratorProtocol {
        enum PendingWrite {
            case prefix(Int)
            case tail
        }

        var source: HTTPBody.AsyncIterator
        let downloads: StudyExportBrowserDownloads
        let transfer: StudyExportBrowserDownloads.Redemption
        let authorizeTail: @Sendable () async throws -> Void
        var digest = SHA256()
        var remaining: UInt64
        var tail: Element?
        var pendingWrite: PendingWrite?

        mutating func next() async throws -> Element? {
            do {
                // OpenAPI Vapor awaits each body writer future before pulling again.
                if let pendingWrite {
                    self.pendingWrite = nil
                    switch pendingWrite {
                    case .prefix(let count):
                        try await downloads.sent(count, id: transfer.id)
                    case .tail:
                        try await downloads.finishSending(transfer.descriptor.byteCount, id: transfer.id)
                        return nil
                    }
                }
                if let tail {
                    self.tail = nil
                    return try await releaseTail(tail)
                }
                guard remaining > 0 else {
                    return nil
                }
                try await downloads.checkStreaming(transfer.id)
                guard let chunk = try await source.next(), !chunk.isEmpty, chunk.count <= remaining else {
                    throw StudyExportArchiveStorage.Failure.integrityMismatch
                }
                // The session must be live for every chunk. Redemption checked the token, which a large download outlives.
                try await downloads.verifySession(transfer.session)
                try await downloads.checkStreaming(transfer.id)
                digest.update(data: chunk)
                remaining -= UInt64(chunk.count)
                if remaining > 0 {
                    pendingWrite = .prefix(chunk.count)
                    return chunk
                }
                guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == transfer.descriptor.contentSHA256,
                      try await source.next() == nil else {
                    throw StudyExportArchiveStorage.Failure.integrityMismatch
                }
                // Start the native attachment even for a one-segment archive.
                let keep = Swift.min(256 * 1024, Swift.max(1, chunk.count / 2))
                let prefix = chunk.dropLast(keep)
                if prefix.isEmpty {
                    return try await releaseTail(chunk)
                }
                tail = chunk.suffix(keep)
                pendingWrite = .prefix(prefix.count)
                return prefix
            } catch {
                await downloads.fail(transfer.id)
                throw error
            }
        }

        private mutating func releaseTail(_ chunk: Element) async throws -> Element {
            try await downloads.waitForRelease(transfer.id)
            try await authorizeTail()
            try await downloads.verifySession(transfer.session)
            try Task.checkCancellation()
            pendingWrite = .tail
            return chunk
        }
    }

    let source: HTTPBody
    let downloads: StudyExportBrowserDownloads
    let transfer: StudyExportBrowserDownloads.Redemption
    let authorizeTail: @Sendable () async throws -> Void

    var body: HTTPBody { HTTPBody(self, length: source.length, iterationBehavior: .single) }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(
            source: source.makeAsyncIterator(),
            downloads: downloads,
            transfer: transfer,
            authorizeTail: authorizeTail,
            remaining: transfer.descriptor.byteCount
        )
    }
}
