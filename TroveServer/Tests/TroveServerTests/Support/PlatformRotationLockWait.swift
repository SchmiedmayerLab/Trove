// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


enum PlatformRotationLockWait {
    private final class RotationAuthority: Sendable {
        let enabled = Mutex(true)
    }

    static func run(
        on database: any Database,
        vault: ManagedCredentialVault,
        binding denied: PlatformCredentialRotation.Binding,
        expectedVersionID: UUID,
        actor: @escaping IntegrationCredentialRepository.PlatformAuthority
    ) async throws -> (rotation: PlatformCredentialRotation, reenable: @Sendable () -> Void) {
        let waiting = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let acquisitions = Mutex(0)
        let authority = RotationAuthority()
        let rotation = PlatformCredentialRotation(database: database, vault: vault) { _, _ in
            let sequence = acquisitions.withLock { count in
                count += 1
                return count
            }
            if sequence == 3 {
                waiting.continuation.yield(())
                var waiter = release.stream.makeAsyncIterator()
                _ = await waiter.next()
            }
        } prepareAuthority: {
            guard authority.enabled.withLock({ $0 }) else { throw ServerError.forbidden }
            return actor
        }
        let bytes = Data("synthetic-secret".utf8)
        let request = Task {
            defer { waiting.continuation.finish() }
            return try await rotation.rotate(bytes, binding: denied, expectedVersionID: expectedVersionID, validate: { _ in })
        }
        defer {
            release.continuation.finish()
            request.cancel()
        }
        var arrival = waiting.stream.makeAsyncIterator()
        try #require(await arrival.next() != nil)
        authority.enabled.withLock { $0 = false }
        release.continuation.finish()
        await #expect(throws: ServerError.self) { try await request.value }
        return (rotation, { authority.enabled.withLock { $0 = true } })
    }
}


extension PlatformRotationLockWait {
    static func cancelActivation(
        on database: any Database,
        vault: ManagedCredentialVault,
        binding: PlatformCredentialRotation.Binding,
        expectedVersionID: UUID,
        actor: @escaping IntegrationCredentialRepository.PlatformAuthority
    ) async throws -> PlatformCredentialRotation {
        let enteringActivation = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let acquisitions = Mutex(0)
        let rotation = PlatformCredentialRotation(database: database, vault: vault) { _, _ in
            let sequence = acquisitions.withLock { count in
                count += 1
                return count
            }
            if sequence == 4 {
                enteringActivation.continuation.yield(())
                var waiter = release.stream.makeAsyncIterator()
                _ = await waiter.next()
            }
        } prepareAuthority: {
            actor
        }
        let request = Task {
            defer { enteringActivation.continuation.finish() }
            return try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: expectedVersionID) { _ in }
        }
        defer {
            release.continuation.finish()
            request.cancel()
        }
        var arrival = enteringActivation.stream.makeAsyncIterator()
        try #require(await arrival.next() != nil)
        try await database.transaction { transaction in
            let sql = try await IntegrationCredentialRepository.lockPlatformCredential(binding.credentialID, target: binding.target, on: transaction)
            release.continuation.finish()
            try await expectBlockedActivation(on: sql)
            request.cancel()
        }
        try await #require(throws: CancellationError.self) { try await request.value }
        return rotation
    }

    private static func expectBlockedActivation(on sql: any SQLDatabase) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < limit {
            let waiting = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE locktype = 'transactionid' AND NOT granted
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected activation to wait on the held credential row")
    }
}
