// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryDelegationTests {
    struct Fixture: Sendable {
        let scope = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let principal = UUID()

        func withApp(_ body: @escaping @Sendable (Application, RecoveryGateRepository, Accounts) async throws -> Void) async throws {
            try await TestApp.withApp(
                token: .none,
                grantorAuthority: TeamFixtures.liveAccounts,
                repeatableReadDefault: true,
                membershipRecovery: { app in
                    try .active(RecoveryMembershipRuntime(
                        gates: scope.repository(for: app),
                        store: store,
                        epochStarts: [.init(epoch: 1, firstSequence: 1)],
                        principal: { actor, _ in
                            guard actor.subject == "grantor" else { throw RecoveryGateError.missingTarget }
                            return principal
                        }
                    ))
                }
            ) { app, _ in
                let gates = try await scope.install(on: app)
                let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
                let grantor = try await TeamFixtures.token("grantor", groups: ["/Test Group/admin"])
                let member = try await TeamFixtures.token("member", groups: ["/Test Group/researcher"])
                let delegated = try await TestApp.signToken(keys: TeamFixtures.keys(), subject: "grantor", roles: [], clientID: "trove-draft-editor")
                try await body(app, gates, .init(admin: admin, grantor: grantor, member: member, delegated: delegated))
            }
        }
    }

    struct Accounts: Sendable {
        let admin: String
        let grantor: String
        let member: String
        let delegated: String
    }

    static func find(_ id: UUID, study: UUID, app: Application) async throws -> DelegationGrant? {
        try await app.db.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await DelegationRepository.find(id: id, studyID: study, on: transaction)
        }
    }

    static func create(study: UUID, token: String, app: Application) async throws -> DelegationGrant {
        let result = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/delegations") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody([
                "clientId": "trove-draft-editor",
                "preset": Components.Schemas.StudyDelegationPreset.editStudyDraft.rawValue,
                "expiresAt": TroveDateTranscoder().encode(Date().addingTimeInterval(600))
            ])
        }
        try #require(result.status == .created)
        let delegation = try TaskCompletionFixture.decode(Components.Schemas.StudyDelegation.self, from: result)
        let id = try #require(UUID(uuidString: delegation.id))
        return try #require(try await find(id, study: study, app: app))
    }

    static func revoke(_ grant: DelegationGrant, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(grant.studyID)/delegations/\(grant.id)/revoke") {
            $0.bearerAuth(token)
        }
    }

    static func read(_ grant: DelegationGrant, accounts: Accounts, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(grant.studyID)") { request in
            request.bearerAuth(accounts.delegated)
            request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
        }
    }

    static func countRevocation(_ id: UUID, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        return try await sql.raw("SELECT id FROM audit_events WHERE action = 'delegation.revoked' AND target_id = \(bind: id)").all().count
    }

    private static func countDisclosures(_ id: UUID, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        return try await sql.raw("SELECT id FROM audit_events WHERE action = 'delegation.disclosure' AND target_id = \(bind: id)").all().count
    }

    private static func verifyScopedPending(
        _ grant: DelegationGrant, sibling: DelegationGrant, accounts: Accounts, app: Application
    ) async throws {
        #expect(try await read(grant, accounts: accounts, app: app).status != .ok)
        #expect(try await read(sibling, accounts: accounts, app: app).status == .ok)
        let groups = try await app.sendRequest(.GET, "\(apiBasePath)/groups") { $0.bearerAuth(accounts.admin) }
        #expect(groups.status == .ok)
        #expect(try await revoke(grant, token: accounts.member, app: app).status == .forbidden)
    }

    @Test(arguments: [false, true])
    func pendingRevocationFencesItsStudyAndExactRetrySeals(committed: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            let sibling = try await Self.create(study: fixture.scope.second, token: accounts.grantor, app: app)
            let other = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            #expect(try await Self.read(grant, accounts: accounts, app: app).status == .ok)
            await fixture.store.refuse(committed ? "results" : "reservations")
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(grant.studyID))
            guard case .delegation(let request) = pending.operation.request else { throw RecoveryGateError.mismatch }
            #expect(request.delegationID == grant.id && request.membershipID == grant.grantorMembershipID)
            #expect(request.principalID == fixture.principal)
            let payload = String(decoding: try RecoveryJournalEncoding.encode(pending.operation.request), as: UTF8.self)
            #expect(!payload.contains(grant.grantor.subject) && !payload.contains(grant.clientID))
            #expect((try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt != nil) == committed)
            #expect(try await Self.revoke(other, token: accounts.admin, app: app).status == .serviceUnavailable)
            try await Self.verifyScopedPending(grant, sibling: sibling, accounts: accounts, app: app)
            await fixture.store.refuse(nil)
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status == .ok)
            let settled = try await gates.record(pending.operation.id)
            guard case .delegationRevoked(let effect) = settled.outbox?.outcome else { throw RecoveryGateError.mismatch }
            #expect(settled.sealed)
            #expect(try await Self.read(grant, accounts: accounts, app: app).status == .forbidden)
            #expect(try await Self.read(other, accounts: accounts, app: app).status == .ok)
            #expect(try await Self.revoke(grant, token: accounts.grantor, app: app).status == .ok)
            let time = try await app.db.transaction { try await DelegationRepository.times(grant.id, on: $0).revoked }
            #expect(time == effect.effectiveAtMicroseconds)
            #expect(try await Self.countRevocation(grant.id, on: app.db) == 1)
            #expect(try await Self.countDisclosures(grant.id, on: app.db) == 2)
        }
    }

    @Test
    func originalMembershipAndLaterMembershipRemainDistinct() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let old = try await Self.create(study: study, token: accounts.grantor, app: app)
            try await TeamFixtures.removeMembership(from: fixture.scope.team, on: app.db, of: "grantor")
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "grantor")
            let fresh = try await Self.create(study: study, token: accounts.grantor, app: app)
            #expect(fresh.grantorMembershipID != old.grantorMembershipID)
            #expect(try await Self.read(old, accounts: accounts, app: app).status == .forbidden)
            await fixture.store.refuse("reservations")
            #expect(try await Self.revoke(old, token: accounts.grantor, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(study))
            guard case .delegation(let request) = pending.operation.request else { throw RecoveryGateError.mismatch }
            #expect(request.membershipID == old.grantorMembershipID)
            await fixture.store.refuse(nil)
            #expect(try await Self.revoke(old, token: accounts.admin, app: app).status == .ok)
            #expect(try await Self.read(fresh, accounts: accounts, app: app).status == .ok)
            #expect(try await Self.read(old, accounts: accounts, app: app).status == .forbidden)
        }
    }

    @Test
    func expiredDelegationCanBeRevokedByGrantorAfterLossOfEditAccess() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await gates.transaction { transaction, _ in
                let member = AuditActor(issuer: TestApp.researcherIssuer, subject: "grantor")
                let membership = try #require(try await TeamAuthority.membership(of: member, in: fixture.scope.team, on: transaction))
                let created = membership.since.addingTimeInterval(0.001)
                let grant = DelegationGrant(
                    id: UUID(),
                    studyID: fixture.scope.first,
                    groupID: fixture.scope.team,
                    grantorMembershipID: membership.id,
                    grantor: member,
                    clientID: "trove-draft-editor",
                    preset: .editStudyDraft,
                    createdAt: created,
                    expiresAt: created.addingTimeInterval(0.001)
                )
                try await DelegationRepository.create(grant, on: transaction)
                return grant
            }
            try await TeamFixtures.synchronize(subject: "grantor", paths: ["/Test Group/researcher"], on: app.db)
            #expect(grant.expiresAt < Date())
            #expect(try await Self.read(grant, accounts: accounts, app: app).status == .forbidden)
            #expect(try await Self.revoke(grant, token: accounts.grantor, app: app).status == .ok)
            #expect(try await Self.countRevocation(grant.id, on: app.db) == 1)
            #expect(try await gates.pendingStudy(grant.studyID) == nil)
        }
    }

    @Test
    func failedRevocationAuditRollsBackAndExactRetryFinishes() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let grant = try await Self.create(study: fixture.scope.first, token: accounts.grantor, app: app)
            try await TaskCompletionFixture.failAudit(.delegationRevoked, on: app)
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status != .ok)
            #expect(try await Self.find(grant.id, study: grant.studyID, app: app)?.revokedAt == nil)
            #expect(try await Self.countRevocation(grant.id, on: app.db) == 0)
            let pending = try #require(try await gates.pendingStudy(grant.studyID))
            #expect(pending.outbox == nil)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            #expect(try await Self.revoke(grant, token: accounts.admin, app: app).status == .ok)
            #expect(try await gates.record(pending.operation.id).sealed)
        }
    }
}
