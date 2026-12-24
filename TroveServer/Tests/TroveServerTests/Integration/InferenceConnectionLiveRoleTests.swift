// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct InferenceConnectionLiveRoleTests {
    enum CheckStage: CaseIterable { case reservation, read, send }

    enum PolicyMutation: CaseIterable {
        case approve, staleApproval, revoke

        var request: InferenceConnectionService.PolicyApprovalRequest {
            .init(
                routeGeneration: 1,
                routeRevision: self == .staleApproval ? "superseded" : "reviewed-check",
                evidenceSHA256: String(repeating: "a", count: 64),
                validUntil: Date().addingTimeInterval(300),
                allowedActors: [InferenceConnectionServiceTests.actor().auditContext.actor]
            )
        }
    }

    /// Try a conflicting lock on an independent connection without waiting or changing a row.
    private static func writerIsLocked(_ connection: UUID, on observer: any SQLDatabase) async throws -> Bool {
        if observer.dialect.name == "sqlite" {
            do {
                try await observer.raw("BEGIN IMMEDIATE").run()
            } catch let error as SQLiteError where error.reason == .busy {
                return true
            }
            try await observer.raw("ROLLBACK").run()
        } else {
            do {
                try await observer.raw("SELECT id FROM inference_connections WHERE id = \(bind: connection) FOR UPDATE NOWAIT").run()
            } catch let error as PSQLError where error.serverInfo?[.sqlState] == "55P03" {
                return true
            }
        }
        return false
    }

    static func withRoleLoss(
        on app: Application,
        group: UUID,
        connection: UUID,
        isArmed: @escaping @Sendable () -> Bool,
        perform: @escaping @Sendable (AuthorizationService) async throws -> Void
    ) async throws {
        let groupName = try #require(try await Group.find(group, on: app.db)).name
        let observer: any Database
        if let directory = TestDatabase.sqliteDirectory(for: app) {
            let id = DatabaseID(string: "writer-observer")
            app.databases.use(.sqlite(.file(directory.appendingPathComponent("authority.sqlite3").path)), as: id, isDefault: false)
            observer = app.db(id)
        } else {
            observer = app.db
        }
        let context = AuthContext.current
        try await observer.withConnection { (lease: any Database) async throws in
            let sql = try #require(lease as? any SQLDatabase)
            if sql.dialect.name == "sqlite" {
                try await sql.raw("PRAGMA busy_timeout = 0").run()
            }
            try #require(try await !writerIsLocked(connection, on: sql))
            let revoked = Mutex(false)
            let authority = GrantorAuthorityProvider { actor in
                if isArmed(), try await writerIsLocked(connection, on: sql) {
                    revoked.withLock { $0 = true }
                }
                let paths = revoked.withLock { $0 } ? [] : ["/\(groupName)/admin", "/\(groupName)/principal-investigator"]
                return .init(
                    issuer: actor.issuer,
                    subject: actor.subject,
                    enabled: true,
                    roles: [TestApp.researcherRole],
                    groupMemberships: paths.map { .init(path: $0, parentID: group) }
                )
            }
            try await AuthContext.$current.withValue(context) {
                try await perform(.init(grantorAuthority: authority))
            }
            #expect(revoked.withLock { $0 })
        }
    }

    private static func checkLedger(stage: CheckStage, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("SELECT result FROM inference_connection_check_attempts").all()
        let audits = try await sql.raw("SELECT id FROM audit_events WHERE action = 'inference.connection.check.intent'").all()
        #expect(audits.count == rows.count)
        if stage == .reservation {
            #expect(rows.isEmpty)
        } else {
            try #require(rows.count == 1)
            #expect(try rows[0].decode(column: "result", as: String?.self) == (stage == .read ? "not_sent" : nil))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: CheckStage.allCases)
    func teamCheckRequiresCurrentRole(stage: CheckStage) async throws {
        let armed = Mutex(stage == .reservation)
        let sends = Mutex(0)
        let store = InferenceConnectionCheckDispatchTests.Store()
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            let original = try await InferenceConnectionCheckDispatchTests.service(
                database: app.db,
                store: store,
                group: group,
                complete: true,
                actorSubject: "manager",
                beforeRead: { if stage == .read { armed.withLock { $0 = true } } },
                beforeCheckDispatch: { if stage == .send { armed.withLock { $0 = true } } },
                duringCheck: { sends.withLock { $0 += 1 } }
            )
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor()) {
                let id = try await original.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await original.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                try await Self.withRoleLoss(on: app, group: group, connection: id, isArmed: { armed.withLock { $0 } }) { authorization in
                    let service = InferenceConnectionService(database: app.db, authorization: authorization, routes: original.routes)
                    if stage == .reservation {
                        await #expect { try await service.check(groupID: group, connectionID: id) } throws: {
                            ($0 as? ServerError)?.status == .forbidden
                        }
                    } else {
                        let outcome = try await service.check(groupID: group, connectionID: id)
                        #expect(outcome == .failed)
                    }
                }
            }
            #expect(await store.reads.count == (stage == .send ? 1 : 0))
            #expect(sends.withLock { $0 } == 0)
            try await Self.checkLedger(stage: stage, on: app.db)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func fencedCheckRequiresCurrentRole(assigned: Bool) async throws {
        typealias Checks = InferenceConnectionCheckDispatchTests
        let store = Checks.Store()
        let assignedReads = Mutex(0)
        let sends = Mutex(0)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            let shared = assigned ? try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: "registered", digest: String(repeating: "a", count: 64), group: group, database: app.db
            ) : nil
            let vault = try shared.map { try Checks.checkVault(shared: $0, beforeRead: {}, startRead: { assignedReads.withLock { $0 += 1 } }) }
            let original = try await Checks.service(
                database: app.db,
                store: store,
                group: group,
                complete: false,
                actorSubject: "manager",
                platformCredentialVault: vault,
                duringCheck: { sends.withLock { $0 += 1 } }
            )
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor()) {
                let id = try await original.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await original.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                if let shared {
                    _ = try await Checks.selectAssignedCheckCredential(shared, group: group, connection: id, service: original)
                }
                // An incomplete provider response leaves the original intent fenced.
                try #require(try await original.check(groupID: group, connectionID: id) == .failed)
                await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                    try await original.check(groupID: group, connectionID: id)
                }
                try await Self.withRoleLoss(on: app, group: group, connection: id, isArmed: { true }) { authorization in
                    let service = InferenceConnectionService(database: app.db, authorization: authorization, routes: original.routes)
                    await #expect { try await service.check(groupID: group, connectionID: id) } throws: {
                        ($0 as? ServerError)?.status == .forbidden
                    }
                }
            }
            #expect(await store.reads.count == (assigned ? 0 : 1))
            #expect(assignedReads.withLock { $0 } == (assigned ? 1 : 0))
            #expect(sends.withLock { $0 } == 1)
            try await Self.checkLedger(stage: .send, on: app.db)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: PolicyMutation.allCases)
    func policyMutationRequiresCurrentRole(mutation: PolicyMutation) async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Inference").requireId()
            let original = try await InferenceConnectionCheckDispatchTests.service(database: app.db, store: .init(), group: group, complete: true)
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor(investigator: true)) {
                let id = try await original.create(groupID: group, routeID: "registered", label: "Policy")
                let armed = Mutex(false)
                try await Self.withRoleLoss(on: app, group: group, connection: id, isArmed: { armed.withLock { $0 } }) { authorization in
                    let service = InferenceConnectionService(database: app.db, authorization: authorization, routes: original.routes)
                    let request = mutation.request
                    if mutation == .staleApproval {
                        await #expect(throws: InferenceConnectionService.Failure.policyChanged) {
                            try await service.approvePolicy(groupID: group, connectionID: id, request: request)
                        }
                    }
                    let approval = mutation == .revoke ? try await service.approvePolicy(groupID: group, connectionID: id, request: request) : nil
                    let sql = try #require(app.db as? any SQLDatabase)
                    let audits = try await sql.raw("SELECT id FROM audit_events").all().count
                    armed.withLock { $0 = true }
                    await #expect {
                        if let approval {
                            try await service.revokePolicy(groupID: group, connectionID: id, approvalID: approval.id)
                        } else {
                            _ = try await service.approvePolicy(groupID: group, connectionID: id, request: request)
                        }
                    } throws: { ($0 as? ServerError)?.status == .forbidden }
                    let rows = try await sql.raw("SELECT id, revoked_at FROM inference_connection_approvals").all()
                    try #require(rows.count == (mutation == .revoke ? 1 : 0))
                    if let approval {
                        #expect(try rows[0].decode(column: "id", as: UUID.self) == approval.id)
                        #expect(try rows[0].decode(column: "revoked_at", as: Date?.self) == nil)
                    }
                    #expect(try await sql.raw("SELECT id FROM audit_events").all().count == audits)
                }
            }
        }
    }
}
