// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


/// Holds the next callers of `pass` after `arm`. Armed at the end of rendering, it holds publication at its authority check, when it
/// has its locks and has written the index.
actor ExportGate {
    /// The operation ended without an error before all armed callers had reached the gate.
    struct EndedEarly: Error {}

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

    /// Runs one of several callers. If it fails, the gate opens, because the others would wait for it and the operation for them.
    /// Their cancellation does not reach the body of a Fluent transaction, which runs in its own task.
    nonisolated func openingOnFailure<Value: Sendable>(_ caller: () async throws -> Value) async throws -> Value {
        do {
            return try await caller()
        } catch {
            await open()
            throw error
        }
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
            guard await isReached else {
                _ = try await task.value
                throw EndedEarly()
            }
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
