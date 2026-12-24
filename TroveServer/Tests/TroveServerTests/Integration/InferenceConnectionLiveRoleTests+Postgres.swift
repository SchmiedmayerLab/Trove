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


extension InferenceConnectionLiveRoleTests {
    enum ReservationWait: CaseIterable {
        case allowance, ineligibleSettings, assignedCredential, revokedAssignment

        var blockedQuery: String {
            switch self {
            case .allowance: "pg_catalog.pg_advisory_xact_lock("
            case .ineligibleSettings: "FROM inference_platform_default WHERE singleton = 1 FOR SHARE"
            case .assignedCredential, .revokedAssignment: "FOR SHARE OF credential"
            }
        }
    }

    private final class ReservationFixture: Sendable {
        typealias Checks = InferenceConnectionCheckDispatchTests

        let group = UUID()
        let granted = Mutex(true)
        let store = Checks.Store()
        let assignedReads = Mutex(0)
        let sends = Mutex(0)
        let wait: ReservationWait
        let shared: IntegrationCredentialRepositoryTests.Fixture

        init(_ wait: ReservationWait) throws {
            self.wait = wait
            let route = InferenceConnectionService.ReviewedCredentialRoute(
                id: "registered", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
            )
            shared = .init(target: try route.target())
        }

        func runtime(on app: Application) async throws -> InferenceConnectionHTTPRuntime {
            try await GroupFixtures.createGroup(on: app.db, id: group, name: "Inference")
            let vault = try Checks.checkVault(shared: shared, beforeRead: {}, startRead: { self.assignedReads.withLock { $0 += 1 } })
            let original = try await Checks.service(
                database: app.db,
                store: store,
                group: group,
                complete: true,
                actorSubject: "researcher-test-user",
                platformCredentialVault: vault,
                duringCheck: { self.sends.withLock { $0 += 1 } }
            )
            try await AuthContext.$current.withValue(InferenceConnectionServiceTests.actor()) {
                let connection = try await original.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await original.rotate(groupID: group, connectionID: connection, credential: Data("active-check-fixture".utf8))
                if wait == .assignedCredential || wait == .revokedAssignment {
                    try await app.db.transaction { try await IntegrationCredentialRepositoryTests.seed(self.shared, group: self.group, on: $0) }
                    _ = try await Checks.selectAssignedCheckCredential(shared, group: group, connection: connection, service: original)
                } else if wait == .ineligibleSettings {
                    let sql = try #require(app.db as? any SQLDatabase)
                    let prior = try await InferencePlatformDefault.read(on: sql)
                    let (_, access) = try await InferencePlatformDefaultEligibilityTests.platformAccess()
                    _ = try await original.setPlatformDefault(.init(
                        expectedRevision: prior.revision, routeID: "registered", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
                    ), access: access)
                }
            }
            let authorization = AuthorizationService(grantorAuthority: .init { actor in
                let membership = GrantorAuthority.GroupMembership(path: "/Inference/admin", parentID: self.group)
                return .init(
                    issuer: actor.issuer,
                    subject: actor.subject,
                    enabled: true,
                    roles: [TestApp.researcherRole],
                    groupMemberships: self.granted.withLock { $0 } ? [membership] : []
                )
            })
            let key = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            return .init(service: .init(database: app.db, authorization: authorization, routes: original.routes), authentication: key)
        }

        func hold(on transaction: any Database, sql: any SQLDatabase) async throws {
            switch wait {
            case .allowance:
                try await HostedAuthoringUsage.lockAllowance("check-pool", on: transaction, sql: sql)
            case .ineligibleSettings:
                try await sql.raw("SELECT singleton FROM inference_platform_default WHERE singleton = 1 FOR UPDATE").run()
            case .assignedCredential:
                _ = try await IntegrationCredentialRepository.lockPlatformCredential(shared.credential, target: shared.target, on: transaction)
            case .revokedAssignment:
                // This writer holds the credential row until its assignment revocation commits.
                try await IntegrationCredentialRepository.revokePlatformAssignment(
                    shared.grant(group: group),
                    target: shared.target,
                    on: transaction,
                    refreshAuthority: { IntegrationCredentialRepositoryTests.platformActor }
                )
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL lock waits"), arguments: ReservationWait.allCases)
    func checkLosesRoleWhileBlocked(wait: ReservationWait) async throws {
        let fixture = try ReservationFixture(wait)
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: fixture.runtime) { app, token in
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT id FROM inference_connections WHERE group_id = \(bind: fixture.group)").first())
            let connection = try row.decode(column: "id", as: UUID.self)
            let request = AuthRouteRequest(.POST, "\(apiBasePath)/groups/\(fixture.group)/inference-connections/\(connection)/check")
            let (pending, auditCount) = try await app.db.transaction { held in
                let holder = try #require(held as? any SQLDatabase)
                try await fixture.hold(on: held, sql: holder)
                let auditCount = try await holder.raw("SELECT id FROM audit_events").all().count
                let pending = Task { try await request.send(on: app, token: token).status }
                do {
                    try await InferenceConnectionServiceTests.waitForCredentialLock(on: holder)
                    let selectWaiter = holder.raw("""
                        SELECT query FROM pg_stat_activity WHERE datname = current_database() AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                        """)
                    let waiter = try #require(try await selectWaiter.first())
                    try #require(try waiter.decode(column: "query", as: String.self).contains(wait.blockedQuery))
                    fixture.granted.withLock { $0 = false }
                } catch {
                    pending.cancel()
                    throw error
                }
                return (pending, auditCount)
            }
            #expect(try await pending.value == .forbidden)
            if wait == .ineligibleSettings || wait == .revokedAssignment {
                fixture.granted.withLock { $0 = true }
                try await request.expectStatus(.serviceUnavailable, on: app, token: token)
            }
            #expect(try await sql.raw("SELECT id FROM audit_events").all().count == auditCount)
            #expect(try await sql.raw("SELECT audit_id FROM inference_connection_check_attempts").all().isEmpty)
            #expect(await fixture.store.reads.isEmpty)
            #expect(fixture.assignedReads.withLock { $0 } == 0)
            #expect(fixture.sends.withLock { $0 } == 0)
        }
    }
}
