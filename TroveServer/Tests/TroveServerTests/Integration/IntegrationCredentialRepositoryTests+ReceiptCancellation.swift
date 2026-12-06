// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


extension IntegrationCredentialRepositoryTests {
    private static func receiptVault(
        onStart: @escaping @Sendable () -> Void, wait: @escaping @Sendable () async -> Void
    ) throws -> ManagedCredentialVault {
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture")
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        return ManagedCredentialVault(resource: resource, encryption: encryption) { _, _, _ in
            {
                onStart()
                return .init(response: {
                    await wait()
                    return .init(resource: resource.name, version: "2")
                }, cancel: {})
            }
        } prepareRead: { _ in
            throw ManagedCredentialVault.Failure.unavailable
        }
    }

    private static func cancel(
        _ request: Task<UUID, any Error>, at waiting: AsyncStream<Void>, releasing release: AsyncStream<Void>.Continuation
    ) async {
        var arrival = waiting.makeAsyncIterator()
        let responseStarted = await arrival.next() != nil
        request.cancel()
        release.finish()
        #expect(responseStarted)
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    private static func requireConfirmedReceipt(
        _ binding: PlatformCredentialRotation.Binding, priorVersion: UUID, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let row = try #require(try await sql.raw("""
            SELECT state, secret_version, activation_audit_id FROM integration_credential_versions WHERE id = \(bind: binding.versionID)
            """)
            .first())
        let state = try row.decode(column: "state", as: String.self)
        try #require(state == "confirmed")
        #expect(try row.decode(column: "secret_version", as: String.self) == "2")
        #expect(try row.decode(column: "activation_audit_id", as: UUID?.self) == nil)
        let active = try await sql.raw("""
            SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: binding.credentialID) AND state = 'active'
            """)
            .first()
        #expect(try active?.decode(column: "id", as: UUID.self) == priorVersion)
    }

    @Test
    func cancellingWhileReceivingAValidRotationReceiptPreservesItForActivationRetry() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Receipt cancellation team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let waiting = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let starts = Mutex(0)
            let vault = try Self.receiptVault(onStart: { starts.withLock { $0 += 1 } }) {
                // A response can still arrive when cancellation cannot interrupt the provider.
                let wait = Task {
                    var iterator = release.stream.makeAsyncIterator()
                    _ = await iterator.next()
                }
                waiting.continuation.yield(())
                await wait.value
                #expect(Task.isCancelled)
            }
            let rotation = PlatformCredentialRotation(
                database: app.db, vault: vault, lockReviewedTarget: { _, _ in }, prepareAuthority: { Self.platformActor }
            )
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let request = Task {
                defer { waiting.continuation.finish() }
                return try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: fixture.version) { _ in }
            }
            await Self.cancel(request, at: waiting.stream, releasing: release.continuation)
            try await Self.requireConfirmedReceipt(binding, priorVersion: fixture.version, on: app.db)
            #expect(starts.withLock { $0 } == 1)
            #expect(try await rotation.activateConfirmed(binding, expectedVersionID: fixture.version) == binding.versionID)
            #expect(starts.withLock { $0 } == 1)
        }
    }
}
