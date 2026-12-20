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


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryInvitationCodeTests {
    struct Fixture: Sendable {
        let scope = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let editorPrincipal = UUID()
        let participantPrincipal = UUID()
        let otherPrincipal = UUID()

        func principal(_ actor: AuditActor) throws -> UUID {
            switch actor.subject {
            case "administrator": editorPrincipal
            case "participant": participantPrincipal
            case "other": otherPrincipal
            default: throw RecoveryGateError.missingTarget
            }
        }

        func withApp(_ body: @escaping @Sendable (Application, RecoveryGateRepository, Accounts) async throws -> Void) async throws {
            try await TestApp.withApp(
                token: .participant(subject: "participant"),
                grantorAuthority: TeamFixtures.liveAccounts,
                repeatableReadDefault: true,
                membershipRecovery: { app in
                    try .active(RecoveryMembershipRuntime(
                        gates: scope.repository(for: app),
                        store: store,
                        epochStarts: [.init(epoch: 1, firstSequence: 1)],
                        principal: { actor, _ in try self.principal(actor) }
                    ))
                }
            ) { app, token in
                let gates = try await scope.install(on: app)
                let admin = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
                let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "participant")
                _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "other")
                let other = try await TestApp.signToken(
                    keys: TeamFixtures.keys(), realm: .participant, subject: "other", roles: [TestApp.participantRole], clientID: "trove-app"
                )
                for study in [scope.first, scope.second] {
                    _ = try await PublishedStudyFixtures.createPublishedStudy(
                        on: app.db, studyId: study, enrollmentCondition: .requiresInvitationCode
                    )
                }
                let accounts = try Accounts(editor: admin, participant: #require(token), other: other, participantID: participant.requireID())
                try await body(app, gates, accounts)
            }
        }
    }

    struct Accounts: Sendable {
        let editor: String
        let participant: String
        let other: String
        let participantID: UUID
    }

    static func create(study: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/invitation-codes") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(Components.Schemas.InvitationCodeCreateInput(count: 1))
        }
    }

    static func code(study: UUID, token: String, app: Application) async throws -> InvitationCode {
        let result = try await create(study: study, token: token, app: app)
        try #require(result.status == .created)
        let response = try #require(result.content.decode([Components.Schemas.InvitationCodeResponse].self).first)
        return try #require(try await InvitationCode.find(UUID(uuidString: response.id), on: app.db))
    }

    static func delete(_ code: UUID, study: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.DELETE, "\(apiBasePath)/studies/\(study)/invitation-codes/\(code)") { $0.bearerAuth(token) }
    }

    static func redeem(_ code: String, study: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/participant/studies/\(study)/enrollments") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(["invitationCode": code])
        }
    }

    private static func submit(
        _ code: InvitationCode, redeeming: Bool, accounts: Accounts, app: Application
    ) async throws -> TestingHTTPResponse {
        if redeeming {
            return try await redeem(code.code, study: code.$study.id, token: accounts.participant, app: app)
        }
        return try await delete(code.requireID(), study: code.$study.id, token: accounts.editor, app: app)
    }

    static func countAudit(code: UUID, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        return try await sql.raw("""
            SELECT id FROM audit_events WHERE target_id = \(bind: code)
                AND action IN ('study.invitation-code.deleted', 'study.invitation-code.redeemed')
            """)
            .all().count
    }

    private static func checkPendingAdmission(_ code: InvitationCode, accounts: Accounts, committed: Bool, app: Application) async throws {
        let wrong = try await redeem(code.code, study: code.$study.id, token: accounts.other, app: app)
        #expect(wrong.status == .serviceUnavailable)
        if committed {
            let list = try await app.sendRequest(.GET, "\(apiBasePath)/participant/enrollments") { $0.bearerAuth(accounts.participant) }
            #expect(list.status == .serviceUnavailable)
        }
    }

    private static func checkCredentialRetirement(_ original: InvitationCode, redeeming: Bool, otherStudy: UUID, app: Application) async throws {
        let id = try original.requireID()
        let stored = try #require(try await InvitationCodeRepository(database: app.db).find(id: id, studyId: original.$study.id))
        let representationMatches = stored.code == InvitationCode.retiredMarker(id) && stored.credentialVerifier == original.credentialVerifier
        #expect(representationMatches)
        let response = try Components.Schemas.InvitationCodeResponse(stored)
        #expect(response.code == nil && response.used == redeeming && (response.enrollmentId != nil) == redeeming)
        let sql = try #require(app.db as? any SQLDatabase)
        let nativeVerifier = try await sql.raw("SELECT credential_verifier FROM invitation_code_retirements WHERE id = \(bind: id)")
            .first(decodingColumn: "credential_verifier", as: String.self)
        let retainsVerifier = nativeVerifier == original.credentialVerifier
        #expect(retainsVerifier)
        #expect(try await InvitationCodeRepository(database: app.db).codeExists(original.code))
        await #expect {
            try await InvitationCode(studyId: otherStudy, code: original.code).save(on: app.db)
        } throws: { error in
            (error as? any DatabaseError)?.isConstraintFailure == true
        }
    }

    @Test(arguments: [false, true], [false, true])
    func pendingRetryRetiresExactlyOnce(redeeming: Bool, committed: Bool) async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let id = try code.requireID()
            await fixture.store.refuse(committed ? "results" : "reservations")
            #expect(try await Self.submit(code, redeeming: redeeming, accounts: accounts, app: app).status == .serviceUnavailable)
            let pending = try #require(try await gates.pendingStudy(study))
            guard case .invitationCode(let request) = pending.operation.request else { throw RecoveryGateError.mismatch }
            #expect(request.codeID == id && (request.redemption != nil) == redeeming)
            let retired = try await InvitationCodeRepository.retirement(id, on: app.db)
            #expect((retired != nil) == committed)
            let journal = try String(decoding: RecoveryJournalEncoding.encode(request), as: UTF8.self)
            let containsCredential = journal.contains(code.code) || journal.contains(code.credentialVerifier)
            #expect(!containsCredential)
            if committed { try await Self.checkCredentialRetirement(code, redeeming: redeeming, otherStudy: fixture.scope.second, app: app) }
            #expect(try await Self.countAudit(code: id, on: app.db) == (committed ? 1 : 0))
            #expect(try await Self.submit(code, redeeming: !redeeming, accounts: accounts, app: app).status == .serviceUnavailable)
            if redeeming { try await Self.checkPendingAdmission(code, accounts: accounts, committed: committed, app: app) }
            #expect(try await Self.create(study: fixture.scope.second, token: accounts.editor, app: app).status == .created)
            await fixture.store.refuse(nil)
            let result = try await Self.submit(code, redeeming: redeeming, accounts: accounts, app: app)
            #expect(result.status == (redeeming ? .created : .noContent))
            let retry = try await Self.submit(code, redeeming: redeeming, accounts: accounts, app: app)
            #expect(retry.status == result.status)
            if redeeming {
                let original = try result.content.decode(Components.Schemas.EnrollmentResponse.self)
                #expect(try retry.content.decode(Components.Schemas.EnrollmentResponse.self).id == original.id)
            }
            #expect(try await gates.record(pending.operation.id).sealed)
            try await Self.checkCredentialRetirement(code, redeeming: redeeming, otherStudy: fixture.scope.second, app: app)
            #expect(try await Self.redeem(code.code, study: study, token: accounts.other, app: app).status == .badRequest)
            #expect(try await Self.countAudit(code: id, on: app.db) == 1)
            #expect(try await Enrollment.query(on: app.db).filter(\.$study.$id == study).count() == (redeeming ? 1 : 0))
        }
    }

    @Test
    func auditFailureRollsBackRedemptionAndExactRetryCanFinish() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            #expect(try await Self.delete(UUID(), study: study, token: accounts.editor, app: app).status == .notFound)
            #expect(try await gates.pendingStudy(study) == nil)
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let id = try code.requireID()
            try await TaskCompletionFixture.failAudit(.invitationCodeRedeemed, on: app)
            #expect(try await Self.redeem(code.code, study: study, token: accounts.participant, app: app).status != .created)
            #expect(try await InvitationCodeRepository.retirement(id, on: app.db) == nil)
            #expect(try await Enrollment.query(on: app.db).filter(\.$study.$id == study).count() == 0)
            #expect(try await Self.countAudit(code: id, on: app.db) == 0)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            #expect(try await Self.redeem(code.code, study: study, token: accounts.participant, app: app).status == .created)
            #expect(try await Self.countAudit(code: id, on: app.db) == 1)
            #expect(try await gates.pendingStudy(study) == nil)
        }
    }

    @Test
    func simultaneousRedemptionAndDeletionHaveOneWinner() async throws {
        let fixture = Fixture()
        try await fixture.withApp { app, gates, accounts in
            let study = fixture.scope.first
            let code = try await Self.code(study: study, token: accounts.editor, app: app)
            let id = try code.requireID()
            async let deleting = Self.delete(id, study: study, token: accounts.editor, app: app)
            async let redeeming = Self.redeem(code.code, study: study, token: accounts.participant, app: app)
            let (removed, enrolled) = try await (deleting, redeeming)
            #expect((removed.status == .noContent) != (enrolled.status == .created))
            let retired = try #require(try await InvitationCodeRepository.retirement(id, on: app.db))
            #expect((retired.request.redemption != nil) == (enrolled.status == .created))
            #expect(try await Enrollment.query(on: app.db).filter(\.$study.$id == study).count() == (enrolled.status == .created ? 1 : 0))
            #expect(try await Self.countAudit(code: id, on: app.db) == 1)
            #expect(try await gates.pendingStudy(study) == nil)
        }
    }
}
