//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import OpenAPIRuntime


/// Preserves request bytes while keeping overflow distinguishable from a failed body read.
enum BoundedRequestBody {
    enum ReadError: Error, Equatable {
        case tooLarge
        case lengthMismatch
    }

    /// Passes chunks on until they exceed the limit, so the reader never holds more than the limit.
    private struct LimitedChunks: AsyncSequence, Sendable {
        struct Iterator: AsyncIteratorProtocol {
            var upstream: HTTPBody.AsyncIterator
            var remainingBytes: Int

            mutating func next() async throws -> HTTPBody.ByteChunk? {
                guard let chunk = try await upstream.next() else {
                    return nil
                }
                guard chunk.count <= remainingBytes else { throw ReadError.tooLarge }
                remainingBytes -= chunk.count
                return chunk
            }
        }

        let body: HTTPBody
        let maximumBytes: Int

        func makeAsyncIterator() -> Iterator {
            .init(upstream: body.makeAsyncIterator(), remainingBytes: maximumBytes)
        }
    }

    /// Keeps the body streaming: a declared overflow is refused here, any other when its first excess byte arrives.
    static func limit(_ body: HTTPBody, to maximumBytes: Int) throws -> HTTPBody {
        precondition(maximumBytes >= 0)
        if case .known(let length) = body.length, length > maximumBytes { throw ReadError.tooLarge }
        return HTTPBody(
            LimitedChunks(body: body, maximumBytes: maximumBytes), length: body.length, iterationBehavior: body.iterationBehavior
        )
    }

    static func collect(_ body: HTTPBody, upTo maximumBytes: Int) async throws -> Data {
        precondition(maximumBytes >= 0)
        try Task.checkCancellation()
        if case .known(let length) = body.length {
            guard length >= 0 else { throw ReadError.lengthMismatch }
            guard length <= maximumBytes else { throw ReadError.tooLarge }
        }
        var bytes = Data()
        for try await chunk in body {
            try Task.checkCancellation()
            guard chunk.count <= maximumBytes - bytes.count else { throw ReadError.tooLarge }
            bytes.append(contentsOf: chunk)
        }
        // Some sequences end normally on cancellation. Their prefix is not a complete request.
        try Task.checkCancellation()
        if case .known(let length) = body.length, length != bytes.count {
            throw ReadError.lengthMismatch
        }
        return bytes
    }
}
