// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// Redemption and deletion each retire a code once: the plaintext is erased, one event is recorded, and neither the
/// code nor its identity can be used again.
struct InvitationCodeRetirementTests {
    private struct Accounts: Sendable {
        let study: UUID
        let editor: String
        let participant: String
        let other: String
    }

    private static func withApp(_ body: @escaping @Sendable (Application, Accounts) async throws -> Void) async throws {
        try await TestApp.withApp(token: .participant(subject: "participant"), grantorAuthority: TeamFixtures.liveAccounts) { app, token in
            let editor = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            let other = try await TestApp.signToken(
                keys: TeamFixtures.keys(), realm: .participant, subject: "other", roles: [TestApp.participantRole], clientID: "trove-app"
            )
            for subject in ["participant", "other"] {
                try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
            }
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId()).requireId()
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, enrollmentCondition: .requiresInvitationCode)
            try await body(app, Accounts(study: study, editor: editor, participant: #require(token), other: other))
        }
    }

    private static func code(_ accounts: Accounts, on app: Application) async throws -> (id: UUID, value: String) {
        let result = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(accounts.study)/invitation-codes") { request in
            request.bearerAuth(accounts.editor)
            try request.encodeJSONBody(Components.Schemas.InvitationCodeCreateInput(count: 1))
        }
        try #require(result.status == .created)
        let code = try #require(result.content.decode([Components.Schemas.InvitationCodeResponse].self).first)
        return (try #require(UUID(uuidString: code.id)), try #require(code.code))
    }

    private static func delete(_ code: UUID, _ accounts: Accounts, on app: Application) async throws -> HTTPStatus {
        try await app.sendRequest(.DELETE, "\(apiBasePath)/studies/\(accounts.study)/invitation-codes/\(code)") {
            $0.bearerAuth(accounts.editor)
        }
        .status
    }

    private static func redeem(_ code: String, token: String, _ accounts: Accounts, on app: Application) async throws -> HTTPStatus {
        try await app.sendRequest(.POST, "\(apiBasePath)/participant/studies/\(accounts.study)/enrollments") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(["invitationCode": code])
        }
        .status
    }

    private static func events(_ code: UUID, on app: Application) async throws -> [String] {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("""
            SELECT action FROM audit_events WHERE target_id = \(bind: code) AND action LIKE 'study.invitation-code.%'
            """)
            .all(decodingColumn: "action", as: String.self)
    }

    private static func enrollments(on app: Application) async throws -> Int {
        try await Enrollment.query(on: app.db).count()
    }

    @Test(arguments: [false, true])
    func retirementErasesTheCodeOnce(redeeming: Bool) async throws {
        try await Self.withApp { app, accounts in
            let code = try await Self.code(accounts, on: app)
            if redeeming {
                #expect(try await Self.redeem(code.value, token: accounts.participant, accounts, on: app) == .created)
                #expect(try await Self.redeem(code.value, token: accounts.participant, accounts, on: app) == .badRequest)
                #expect(try await Self.delete(code.id, accounts, on: app) == .conflict)
            } else {
                #expect(try await Self.delete(code.id, accounts, on: app) == .noContent)
                #expect(try await Self.delete(code.id, accounts, on: app) == .notFound)
            }
            #expect(try await Self.redeem(code.value, token: accounts.other, accounts, on: app) == .badRequest)
            #expect(try await Self.events(code.id, on: app) == ["study.invitation-code." + (redeeming ? "redeemed" : "deleted")])
            #expect(try await Self.enrollments(on: app) == (redeeming ? 1 : 0))
            let stored = try #require(try await InvitationCode.find(code.id, on: app.db))
            #expect(stored.code == nil && stored.retiredAt != nil)
            #expect(try await InvitationCodeRepository(database: app.db).codeExists(code.value))
            await #expect {
                try await InvitationCode(studyId: accounts.study, code: code.value).save(on: app.db)
            } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            let sql = try #require(app.db as? any SQLDatabase)
            for change: SQLQueryString in ["code = \(bind: code.value), retired_at = NULL", "retired_at = \(bind: Date())"] {
                await #expect(throws: (any Error).self) {
                    try await sql.raw("UPDATE invitation_codes SET \(change) WHERE id = \(bind: code.id)").run()
                }
            }
            await #expect(throws: (any Error).self) { try await stored.delete(on: app.db) }
        }
    }

    @Test(arguments: [false, true])
    func auditFailureKeepsTheCodeAvailable(redeeming: Bool) async throws {
        try await Self.withApp { app, accounts in
            let code = try await Self.code(accounts, on: app)
            try await TaskCompletionFixture.failAudit(redeeming ? .invitationCodeRedeemed : .invitationCodeDeleted, on: app)
            let status = redeeming
                ? try await Self.redeem(code.value, token: accounts.participant, accounts, on: app)
                : try await Self.delete(code.id, accounts, on: app)
            #expect(status != .created && status != .noContent)
            #expect(try await InvitationCode.find(code.id, on: app.db)?.code == code.value)
            #expect(try await Self.enrollments(on: app) == 0)
            #expect(try await Self.events(code.id, on: app).isEmpty)
        }
    }

    @Test
    func simultaneousRedemptionAndDeletionHaveOneWinner() async throws {
        try await Self.withApp { app, accounts in
            let code = try await Self.code(accounts, on: app)
            async let deleting = Self.delete(code.id, accounts, on: app)
            async let redeeming = Self.redeem(code.value, token: accounts.participant, accounts, on: app)
            let (deleted, redeemed) = try await (deleting == .noContent, redeeming == .created)
            #expect(deleted != redeemed)
            #expect(try await Self.enrollments(on: app) == (redeemed ? 1 : 0))
            #expect(try await Self.events(code.id, on: app).count == 1)
        }
    }
}
