// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Testing
@testable import TroveServer


/// Holds the next callers of `pass`. The authority check after `arm` is the one that publication makes while it holds its locks.
actor ExportGate {
    private var expected = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private let reached = AsyncStream<Void>.makeStream()

    private var isReached: Bool { expected == 0 && !held.isEmpty }

    func arm(_ count: Int = 1) {
        expected = count
    }

    func pass() async {
        guard expected > 0 else {
            return
        }
        expected -= 1
        if expected == 0 { reached.continuation.finish() }
        await withCheckedContinuation { held.append($0) }
    }

    private func open() {
        expected = 0
        held.forEach { $0.resume() }
        held = []
    }

    /// Runs the body while the armed callers of the operation are held. The gate opens and the operation ends in every case.
    nonisolated func hold<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value, while body: () async throws -> Void
    ) async throws -> Result<Value, any Error> {
        let task = Task {
            defer { reached.continuation.finish() }
            return try await operation()
        }
        for await _ in reached.stream {}
        do {
            try #require(await isReached, "The operation ended before it reached the gate")
            try await body()
        } catch {
            await open()
            _ = await task.result
            throw error
        }
        await open()
        return await task.result
    }

    nonisolated func authority() -> GrantorAuthorityProvider {
        GrantorAuthorityProvider { actor in
            await self.pass()
            return try await FrozenStudyExportTests.live.fetch(actor)
        }
    }
}
