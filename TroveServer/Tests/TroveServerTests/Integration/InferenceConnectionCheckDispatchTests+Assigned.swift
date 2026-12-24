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


extension InferenceConnectionCheckDispatchTests {
    enum AssignedCheckRevocation: CaseIterable, Sendable {
        case beforeRead, beforeProvider, afterProvider
    }

    static func checkVault(
        shared: IntegrationCredentialRepositoryTests.Fixture,
        beforeRead: @escaping @Sendable () async throws -> Void,
        startRead: @escaping @Sendable () -> Void
    ) throws -> InferenceConnectionService.Route.PlatformCredentialVault {
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture")
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let binding = PlatformCredentialRotation.Binding(credentialID: shared.credential, versionID: shared.version, target: shared.target)
        let envelope = try encryption.seal(Data("active-check-fixture".utf8)) { keyID in
            try binding.authenticatedData(resource: resource.name, keyID: keyID)
        }
        let payload = try JSONEncoder().encode(envelope)
        return { custodyID in
            #expect(custodyID == shared.credential)
            return ManagedCredentialVault(resource: resource, encryption: encryption) { _, _, _ in
                Issue.record("The check opened a write path")
                throw ManagedCredentialVault.Failure.unavailable
            } prepareRead: { reference in
                #expect(reference == .init(resource: resource.name, version: "1"))
                try await beforeRead()
                return {
                    startRead()
                    return .init(response: { payload }, cancel: {})
                }
            }
        }
    }

    private static func checkAssignedEvidence(
        shared: IntegrationCredentialRepositoryTests.Fixture,
        epoch: UUID,
        result: String?,
        usage: (input: Int64, output: Int64)?,
        on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT attempt.credential_id, attempt.platform_assignment_id, attempt.platform_version_id,
                attempt.credential_selection_audit_id, attempt.result, attempt.measured_input, attempt.measured_output, audit.inference_dispatch
            FROM inference_connection_check_attempts attempt JOIN audit_events audit ON audit.id = attempt.audit_id
            """)
            .all()
        try #require(rows.count == 1)
        let row = rows[0]
        #expect(try row.decode(column: "credential_id", as: UUID?.self) == nil)
        #expect(try row.decode(column: "platform_assignment_id", as: UUID.self) == shared.assignment)
        #expect(try row.decode(column: "platform_version_id", as: UUID.self) == shared.version)
        #expect(try row.decode(column: "credential_selection_audit_id", as: UUID.self) == epoch)
        #expect(try row.decode(column: "result", as: String?.self) == result)
        #expect(try row.decode(column: "measured_input", as: Int64?.self) == usage?.input)
        #expect(try row.decode(column: "measured_output", as: Int64?.self) == usage?.output)
        let dispatch = try row.decode(column: "inference_dispatch", as: String.self)
        #expect(!dispatch.contains("fixture"))
        #expect(dispatch.hasSuffix("/" + epoch.uuidString.lowercased() + "/assigned/" + shared.assignment.uuidString.lowercased()))
    }

    static func selectAssignedCheckCredential(
        _ shared: IntegrationCredentialRepositoryTests.Fixture, group: UUID, connection: UUID, service: InferenceConnectionService
    ) async throws -> UUID {
        try #require(try await service.selectCredential(.init(
            groupID: group,
            connectionID: connection,
            expectedSelectionID: nil,
            selection: .assigned(assignmentID: shared.assignment, versionID: shared.version)
        )))
    }

    static func revokeAssignedGrant(
        _ shared: IntegrationCredentialRepositoryTests.Fixture, group: UUID, on database: any Database
    ) async throws {
        try await database.transaction {
            try await IntegrationCredentialRepository.revokePlatformAssignment(
                shared.grant(group: group),
                target: shared.target,
                on: $0,
                refreshAuthority: { IntegrationCredentialRepositoryTests.platformActor }
            )
        }
    }

    private static func checkAssignedConnection(
        _ service: InferenceConnectionService, shared: IntegrationCredentialRepositoryTests.Fixture, group: UUID, revocation: AssignedCheckRevocation
    ) async throws {
        try await AuthContext.$current.withValue(Self.actor()) {
            let connection = try await service.create(groupID: group, routeID: "registered", label: "Assigned check")
            _ = try await service.rotate(groupID: group, connectionID: connection, credential: Data("team-check-fixture".utf8))
            let epoch = try await Self.selectAssignedCheckCredential(shared, group: group, connection: connection, service: service)
            #expect(try await service.check(groupID: group, connectionID: connection) == (revocation == .afterProvider ? .passed : .failed))
            let result: String? = switch revocation {
            case .beforeRead: "not_sent"
            // This fixture has no transport receipt to confirm a non-send.
            case .beforeProvider: nil
            case .afterProvider: "passed"
            }
            let usage: (Int64, Int64)? = switch revocation {
            case .beforeRead: (0, 0)
            case .beforeProvider: nil
            case .afterProvider: (12, 1)
            }
            try await Self.checkAssignedEvidence(shared: shared, epoch: epoch, result: result, usage: usage, on: service.database)
        }
    }

    @Test(arguments: AssignedCheckRevocation.allCases)
    func assignedCheckRetainsExactEvidenceWhenTheGrantIsRevoked(revocation: AssignedCheckRevocation) async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let shared = try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: "registered", digest: String(repeating: "a", count: 64), group: group, database: database
            )
            let revoke: @Sendable () async throws -> Void = { try await Self.revokeAssignedGrant(shared, group: group, on: database) }
            let reads = Mutex(0)
            let sends = Mutex(0)
            let teamStore = Store()
            let vault = try Self.checkVault(
                shared: shared,
                beforeRead: { if revocation == .beforeRead { try await revoke() } },
                startRead: { reads.withLock { $0 += 1 } }
            )
            let service = try await Self.service(
                database: database,
                store: teamStore,
                group: group,
                complete: true,
                platformCredentialVault: vault,
                beforeCheckDispatch: { if revocation == .beforeProvider { try await revoke() } },
                duringCheck: {
                    sends.withLock { $0 += 1 }
                    try await revoke()
                }
            )
            try await Self.checkAssignedConnection(service, shared: shared, group: group, revocation: revocation)
            #expect(await teamStore.reads.isEmpty)
            #expect(reads.withLock { $0 } == (revocation == .beforeRead ? 0 : 1))
            #expect(sends.withLock { $0 } == (revocation == .afterProvider ? 1 : 0))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func cancelledAssignedCheckSettlesOnlyExactUsageOnTheOriginalSelection(complete: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let shared = try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: "registered", digest: String(repeating: "a", count: 64), group: group, database: database
            )
            let barrier = InferenceCheckCancellationBarrier()
            let vault = try Self.checkVault(shared: shared, beforeRead: {}, startRead: {})
            let service = try await Self.service(
                database: database, store: Store(), group: group, complete: complete, afterUsage: barrier, platformCredentialVault: vault
            )
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Cancelled assigned check")
                _ = try await service.rotate(groupID: group, connectionID: connection, credential: Data("team-check-fixture".utf8))
                let epoch = try await Self.selectAssignedCheckCredential(shared, group: group, connection: connection, service: service)
                try await barrier.cancelCheck {
                    try await service.check(groupID: group, connectionID: connection)
                } inspect: {
                    try await Self.checkAssignedEvidence(shared: shared, epoch: epoch, result: nil, usage: nil, on: database)
                    let replacement = try await service.selectCredential(.init(
                        groupID: group, connectionID: connection, expectedSelectionID: epoch, selection: .teamOwned
                    ))
                    #expect(replacement != nil && replacement != epoch)
                }
                try await Self.checkAssignedEvidence(
                    shared: shared, epoch: epoch, result: complete ? "failed" : nil, usage: complete ? (12, 1) : nil, on: database
                )
            }
        }
    }
}
