// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Testing
@testable import TroveServer


struct InferenceCheckCancellationBarrier: Sendable {
    private let reached = AsyncStream<Void>.makeStream()
    private let release = AsyncStream<Void>.makeStream()

    func pause() async {
        reached.continuation.yield(())
        var wait = release.stream.makeAsyncIterator()
        _ = await wait.next()
    }

    func cancelCheck(
        _ check: @escaping @Sendable () async throws -> InferenceConnectionCheck.Outcome,
        inspect: () async throws -> Void
    ) async throws {
        let started = ContinuousClock.now
        let request = Task {
            defer { reached.continuation.finish() }
            return try await check()
        }
        defer { release.continuation.finish() }
        try await withTaskCancellationHandler {
            do {
                var arrival = reached.stream.makeAsyncIterator()
                try #require(await arrival.next() != nil, "Check finished before reaching the cancellation point")
                try await inspect()
                request.cancel()
                let outcome = try await request.value
                try Task.checkCancellation()
                #expect(outcome == .failed)
                // The fixture is still holding the response. A service deadline cannot explain this completion.
                #expect(
                    started.duration(to: .now) < .seconds(InferenceConnectionCheck.timeoutSeconds - 1),
                    "Check did not finish before its own deadline"
                )
            } catch {
                request.cancel()
                release.continuation.finish()
                _ = await request.result
                throw error
            }
        } onCancel: {
            request.cancel()
            reached.continuation.finish()
            release.continuation.finish()
        }
    }
}
