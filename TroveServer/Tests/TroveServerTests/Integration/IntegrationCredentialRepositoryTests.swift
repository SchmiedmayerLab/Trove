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
import Vapor


struct IntegrationCredentialRepositoryTests {
    struct Fixture: Sendable {
        let credential = UUID()
        let version = UUID()
        let assignment = UUID()
        let resource = "projects/1/secrets/fixture"
        let target: IntegrationCredentialRepository.Target

        init(target: IntegrationCredentialRepository.Target? = nil) {
            self.target = target ?? .init(adapter: "fixture-adapter", target: "fixture-target", revision: "review-1", operation: "fixture-operation")
        }

        func grant(group: UUID, id: UUID? = nil) -> IntegrationCredentialRepository.Assignment {
            .init(id: id ?? assignment, credentialID: credential, groupID: group)
        }
    }

    static func platformActor() -> AuditEvent.Context {
        .init(actor: .init(issuer: "https://identity.example", subject: "platform-fixture"))
    }

    static func seed(_ fixture: Fixture, group: UUID, on transaction: any Database) async throws {
        try await IntegrationCredentialRepository.createPlatformCredential(
            id: fixture.credential, label: "Fixture credential", target: fixture.target, on: transaction, refreshAuthority: { platformActor }
        )
        try await activateVersion(fixture, version: fixture.version, providerVersion: "1", on: transaction)
        for _ in 0..<2 {
            try await IntegrationCredentialRepository.assignPlatformCredential(
                fixture.grant(group: group), target: fixture.target, on: transaction, refreshAuthority: { platformActor }
            )
        }
    }

    private static func activateVersion(
        _ fixture: Fixture, version: UUID, providerVersion: String, on transaction: any Database, owner: UUID? = nil
    ) async throws {
        let sql = try #require(transaction as? any SQLDatabase)
        // Platform inference rotations reserve a request tag before the provider returns a version.
        let requiresTag = owner == nil && fixture.target.adapter == "inference" && fixture.target.operation == "questionnaire-authoring"
        let keyID: String? = requiresTag ? "test-key" : nil
        let mac: Data? = requiresTag ? Data(repeating: 0xD0, count: 32) : nil
        try await sql.raw("""
            INSERT INTO integration_credential_versions (id, credential_id, secret_resource, state, key_id, credential_mac)
            VALUES (\(bind: version), \(bind: fixture.credential), \(bind: fixture.resource), 'dispatching', \(bind: keyID), \(bind: mac))
            """)
            .run()
        try await sql.raw("""
            UPDATE integration_credential_versions SET state = 'confirmed', secret_version = \(bind: providerVersion) WHERE id = \(bind: version)
            """)
            .run()
        let target = AuditEvent.Target(id: fixture.credential, version: version.uuidString.lowercased())
        let scope = owner.map { AuditEvent.Scope.group(groupID: $0) } ?? .platform
        let action: AuditEvent.Action = owner == nil ? .platformIntegrationCredentialActivated : .integrationCredentialActivated
        let activation = try await AuditRepository.recordMutation(.init(
            context: platformActor(),
            action: action,
            scope: scope,
            target: target
        ), on: transaction).id
        if version != fixture.version {
            try await sql.raw("""
                UPDATE integration_credential_versions SET state = 'retired', retirement_audit_id = \(bind: activation)
                WHERE id = \(bind: fixture.version)
                """)
                .run()
            return
        }
        try await sql.raw("""
            UPDATE integration_credential_versions SET state = 'active', activation_audit_id = \(bind: activation)
            WHERE id = \(bind: version)
            """)
            .run()
    }

    private static func seedTeam(_ fixture: Fixture, owner: UUID, on transaction: any Database) async throws {
        let sql = try #require(transaction as? any SQLDatabase)
        let receipt = try await AuditRepository.recordMutation(.init(
            context: platformActor(),
            action: .integrationCredentialCreated,
            scope: .group(groupID: owner),
            target: .init(id: fixture.credential)
        ), on: transaction)
        let target = fixture.target
        try await sql.raw("""
            INSERT INTO integration_credentials (id, owner_group_id, adapter, target, target_revision, operation, label, creation_audit_id)
            VALUES (\(bind: fixture.credential), \(bind: owner), \(bind: target.adapter), \(bind: target.target), \(bind: target.revision),
                \(bind: target.operation), 'Team credential', \(bind: receipt.id))
            """)
            .run()
        try await activateVersion(fixture, version: fixture.version, providerVersion: "1", on: transaction, owner: owner)
    }

    private static func expectMismatchesDenied(
        _ fixture: Fixture, selection: IntegrationCredentialRepository.Selection, group: UUID, other: UUID, database: any Database
    ) async {
        let changed = IntegrationCredentialRepository.Target(
            adapter: fixture.target.adapter, target: fixture.target.target, revision: "review-2", operation: fixture.target.operation
        )
        let denied = [(other, fixture.target, fixture.version), (group, changed, fixture.version), (group, fixture.target, UUID())]
        for (team, target, version) in denied {
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await database.transaction {
                    try await IntegrationCredentialRepository.resolve(
                        selection, groupID: team, target: target, on: $0, expectedVersionID: version
                    )
                }
            }
        }
    }

    @Test
    func resolutionRequiresTheExactTeamTargetVersionAndAssignment() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Credential team").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other credential team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let selection = IntegrationCredentialRepository.Selection.platformAssignment(fixture.assignment)
            let resolved = try await app.db.transaction {
                try await IntegrationCredentialRepository.resolve(selection, groupID: group, target: fixture.target, on: $0)
            }
            #expect(resolved.credentialID == fixture.credential && resolved.versionID == fixture.version)
            #expect(resolved.reference == .init(resource: fixture.resource, version: "1"))

            await Self.expectMismatchesDenied(fixture, selection: selection, group: group, other: other, database: app.db)
            let replacement = UUID()
            try await app.db.transaction {
                try await IntegrationCredentialRepository.revokePlatformAssignment(
                    fixture.grant(group: group), target: fixture.target, on: $0, refreshAuthority: { Self.platformActor }
                )
                try await IntegrationCredentialRepository.assignPlatformCredential(
                    fixture.grant(group: group, id: replacement), target: fixture.target, on: $0, refreshAuthority: { Self.platformActor }
                )
            }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await app.db.transaction {
                    try await IntegrationCredentialRepository.resolve(selection, groupID: group, target: fixture.target, on: $0)
                }
            }
            let authorized = try await app.db.transaction {
                try await IntegrationCredentialRepository.resolve(.platformAssignment(replacement), groupID: group, target: fixture.target, on: $0)
            }
            #expect(authorized.versionID == fixture.version)
        }
    }

    @Test
    func failedFinalPlatformAuthorityRollsBackCustodyAndItsAudit() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let checks = Mutex(0)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await app.db.transaction { transaction in
                    try await IntegrationCredentialRepository.createPlatformCredential(
                        id: fixture.credential, label: "Fixture credential", target: fixture.target, on: transaction
                    ) {
                        {
                            let first = checks.withLock { count in
                                count += 1
                                return count == 1
                            }
                            guard first else { throw IntegrationCredentialRepository.Failure.unavailable }
                            return Self.platformActor()
                        }
                    }
                }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM integration_credentials WHERE id = \(bind: fixture.credential)").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE target_id = \(bind: fixture.credential)").all().isEmpty)
        }
    }

    @Test
    func rotationAndParentRevocationFenceAnAdmittedAssignment() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Rotation team").requireId()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }
            let selection = IntegrationCredentialRepository.Selection.platformAssignment(fixture.assignment)
            let resolve: @Sendable (UUID?) async throws -> IntegrationCredentialRepository.Version = { expected in
                try await app.db.transaction {
                    try await IntegrationCredentialRepository.resolve(
                        selection, groupID: group, target: fixture.target, on: $0, expectedVersionID: expected
                    )
                }
            }
            let admitted = try await resolve(nil)
            let replacement = UUID()
            try await app.db.transaction { try await Self.activateVersion(fixture, version: replacement, providerVersion: "2", on: $0) }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) { try await resolve(admitted.versionID) }
            #expect(try await resolve(nil).versionID == replacement)
            let revoke: @Sendable (UUID) async throws -> Void = { active in
                try await app.db.transaction {
                    try await IntegrationCredentialRepository.revokePlatformCredential(
                        id: fixture.credential,
                        target: fixture.target,
                        expected: .init(active: active, pending: nil),
                        on: $0,
                        refreshAuthority: { Self.platformActor }
                    )
                }
            }
            await #expect(throws: ServerError.self) { try await revoke(admitted.versionID) }
            #expect(try await resolve(nil).versionID == replacement)
            try await revoke(replacement)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) { try await resolve(replacement) }
        }
    }

    @Test
    func teamCredentialsResolveOnlyForTheirOwnerAndCannotBeAssignedByThePlatform() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Owner team").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Unrelated team").requireId()
            try await app.db.transaction { try await Self.seedTeam(fixture, owner: group, on: $0) }
            let selection = IntegrationCredentialRepository.Selection.teamCredential(fixture.credential)
            let resolved = try await app.db.transaction {
                try await IntegrationCredentialRepository.resolve(selection, groupID: group, target: fixture.target, on: $0)
            }
            #expect(resolved.versionID == fixture.version)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await app.db.transaction {
                    try await IntegrationCredentialRepository.resolve(selection, groupID: other, target: fixture.target, on: $0)
                }
            }
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await app.db.transaction {
                    try await IntegrationCredentialRepository.assignPlatformCredential(
                        fixture.grant(group: other), target: fixture.target, on: $0, refreshAuthority: { Self.platformActor }
                    )
                }
            }
        }
    }
}


extension IntegrationCredentialRepositoryTests {
    private final class RotationAttempts: Sendable {
        let starts = Mutex(0)
        let cancellations = Mutex(0)
        let authorityPreparations = Mutex(0)
    }

    private static func rotationVault(
        confirmed: Bool, attempts: RotationAttempts, cancelWhileAwaiting: Bool = false
    ) throws -> ManagedCredentialVault {
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture")
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let receipt = ManagedCredentialVault.Reference(resource: resource.name, version: "2")
        return ManagedCredentialVault(resource: resource, encryption: encryption) { _, _, _ in
            {
                attempts.starts.withLock { $0 += 1 }
                return .init(response: {
                    if cancelWhileAwaiting {
                        withUnsafeCurrentTask { $0?.cancel() }
                        try Task.checkCancellation()
                    }
                    guard confirmed else { throw ManagedCredentialVault.Failure.unavailable }
                    return receipt
                }, cancel: { attempts.cancellations.withLock { $0 += 1 } })
            }
        } prepareRead: { _ in
            throw ManagedCredentialVault.Failure.unavailable
        }
    }

    @Test
    func authorityRevokedDuringTheDispatchLockWaitPreventsStartAndReleasesTheFence() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Rotation authority team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let attempts = RotationAttempts()
            let vault = try Self.rotationVault(confirmed: true, attempts: attempts)
            let denied = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let bytes = Data("synthetic-secret".utf8)
            let (rotation, reenable) = try await PlatformRotationLockWait.run(
                on: app.db, vault: vault, binding: denied, expectedVersionID: fixture.version, actor: Self.platformActor
            )
            #expect(attempts.starts.withLock { $0 } == 0)
            let sql = try #require(app.db as? any SQLDatabase)
            let aborted = try await sql.raw("SELECT state FROM integration_credential_versions WHERE id = \(bind: denied.versionID)").first()
            #expect(try aborted?.decode(column: "state", as: String.self) == "aborted")
            reenable()
            let retry = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let activated = try await rotation.rotate(bytes, binding: retry, expectedVersionID: fixture.version, validate: { _ in })
            #expect(activated == retry.versionID)
            #expect(attempts.starts.withLock { $0 } == 1)
        }
    }

    @Test(arguments: [false, true])
    func rotationCancellationSeparatesAbortedFromUncertain(afterStart: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Rotation cancellation team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let attempts = RotationAttempts()
            let vault = try Self.rotationVault(confirmed: true, attempts: attempts, cancelWhileAwaiting: afterStart)
            let rotation = PlatformCredentialRotation(database: app.db, vault: vault, lockReviewedTarget: { _, _ in }) {
                let sequence = attempts.authorityPreparations.withLock { count in
                    count += 1
                    return count
                }
                if sequence == 3 && !afterStart {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return Self.platformActor
            }
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let bytes = Data("synthetic-secret".utf8)
            let request = Task {
                try await rotation.rotate(bytes, binding: binding, expectedVersionID: fixture.version, validate: { _ in })
            }
            if afterStart {
                await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) { try await request.value }
            } else {
                await #expect(throws: CancellationError.self) { try await request.value }
            }

            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("""
                SELECT state FROM integration_credential_versions WHERE id = \(bind: binding.versionID)
                """)
                .first())
            #expect(try row.decode(column: "state", as: String.self) == (afterStart ? "uncertain" : "aborted"))
            #expect(attempts.starts.withLock { $0 } == (afterStart ? 1 : 0))
            #expect(attempts.cancellations.withLock { $0 } == (afterStart ? 1 : 0))
            let active = try await sql.raw("SELECT id FROM integration_credential_versions WHERE state = 'active'").first()
            #expect(try active?.decode(column: "id", as: UUID.self) == fixture.version)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires a PostgreSQL credential row lock"))
    func callerCancellationWhileActivationWaitsPreservesTheConfirmedProviderReceipt() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Activation cancellation team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }
            let attempts = RotationAttempts()
            let vault = try Self.rotationVault(confirmed: true, attempts: attempts)
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let rotation = try await PlatformRotationLockWait.cancelActivation(
                on: app.db, vault: vault, binding: binding, expectedVersionID: fixture.version, actor: Self.platformActor
            )

            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("""
                SELECT state, secret_version, activation_audit_id FROM integration_credential_versions WHERE id = \(bind: binding.versionID)
                """)
                .first())
            #expect(try row.decode(column: "state", as: String.self) == "confirmed")
            #expect(try row.decode(column: "secret_version", as: String.self) == "2")
            #expect(try row.decode(column: "activation_audit_id", as: UUID?.self) == nil)
            let active = try await sql.raw("SELECT id FROM integration_credential_versions WHERE state = 'active'").first()
            #expect(try active?.decode(column: "id", as: UUID.self) == fixture.version)
            #expect(try await sql.raw("""
                SELECT id FROM audit_events WHERE target_id = \(bind: fixture.credential)
                    AND target_version = \(bind: binding.versionID.uuidString.lowercased())
                """)
                .all().isEmpty)
            #expect(try await rotation.activateConfirmed(binding, expectedVersionID: fixture.version) == binding.versionID)
            #expect(attempts.starts.withLock { $0 } == 1)
        }
    }

    @Test
    func confirmedRotationCanFinishAfterAuthorityReturnsWithoutAnotherProviderWrite() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Rotation recovery team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let attempts = RotationAttempts()
            let vault = try Self.rotationVault(confirmed: true, attempts: attempts)
            let rotation = PlatformCredentialRotation(database: app.db, vault: vault, lockReviewedTarget: { _, _ in }) {
                let sequence = attempts.authorityPreparations.withLock { count in
                    count += 1
                    return count
                }
                return {
                    guard sequence != 4 else { throw IntegrationCredentialRepository.Failure.unavailable }
                    return Self.platformActor()
                }
            }
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await rotation.rotate(Data("synthetic-secret".utf8), binding: binding, expectedVersionID: fixture.version, validate: { _ in })
            }
            for _ in 0..<2 {
                let version = try await rotation.activateConfirmed(binding, expectedVersionID: fixture.version)
                #expect(version == binding.versionID)
            }
            #expect(attempts.starts.withLock { $0 } == 1)
        }
    }

    @Test(arguments: [true, false])
    func platformRotationPersistsOneAttemptAndPreservesTheActiveVersionOnAmbiguity(confirmed: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Rotation team").requireId()
            let fixture = Fixture()
            try await app.db.transaction { try await Self.seed(fixture, group: group, on: $0) }

            let attempts = RotationAttempts()
            let vault = try Self.rotationVault(confirmed: confirmed, attempts: attempts)
            let rotation = PlatformCredentialRotation(
                database: app.db, vault: vault, lockReviewedTarget: { _, _ in }, prepareAuthority: { Self.platformActor }
            )
            let binding = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            let credential = Data("synthetic-secret".utf8)
            if confirmed {
                let version = try await rotation.rotate(credential, binding: binding, expectedVersionID: fixture.version, validate: { _ in })
                #expect(version == binding.versionID)
            } else {
                await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) {
                    try await rotation.rotate(credential, binding: binding, expectedVersionID: fixture.version, validate: { _ in })
                }
            }

            let resolved = try await app.db.transaction {
                try await IntegrationCredentialRepository.resolve(
                    .platformAssignment(fixture.assignment), groupID: group, target: fixture.target, on: $0
                )
            }
            #expect(resolved.versionID == (confirmed ? binding.versionID : fixture.version))
            #expect(resolved.reference.version == (confirmed ? "2" : "1"))
            let retry = PlatformCredentialRotation.Binding(credentialID: fixture.credential, versionID: UUID(), target: fixture.target)
            await #expect(throws: IntegrationCredentialRepository.Failure.unavailable) {
                try await rotation.rotate(credential, binding: retry, expectedVersionID: fixture.version, validate: { _ in })
            }
            #expect(attempts.starts.withLock { $0 } == 1)
        }
    }
}
