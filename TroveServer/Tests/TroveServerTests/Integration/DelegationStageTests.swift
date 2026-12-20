//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import JWTKit
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


/// Admission, execution, apply and disclosure share one authority check.
struct DelegationStageTests {
    enum Denial: String, CaseIterable, Sendable {
        case revoked, expired, disabled, removedMembership, unavailable
    }

    private static func authority(denial: Denial? = nil) -> GrantorAuthorityProvider {
        .init { actor in
            if denial == .unavailable {
                throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
            }
            return .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: denial != .disabled
            )
        }
    }

    private static func context(
        _ access: KeycloakClientPolicy.Access,
        delegationID: UUID? = nil,
        tokenExpiresAt: Date? = nil
    ) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: "grantor",
            email: "grantor@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: access == .interactive ? "trove-cli" : "trove-draft-editor",
            clientAccess: access,
            delegationID: delegationID,
            tokenExpiresAt: tokenExpiresAt
        )
    }

    private static func recheck(_ app: Application, _ access: DraftAccess, stage: DelegationAuthority.Stage, study: Study) async throws
        -> AuditEvent.Context {
        let authority = app.grove[AuthorizationService.self].delegation
        return try await app.db.transaction { transaction in
            let locked = try await app.grove[StudyRepository.self].lockStudy(id: study.requireId(), on: transaction)
            return try await authority.recheck(access, stage: stage, study: locked, on: transaction)
        }
    }

    @Test(arguments: DelegationAuthority.Stage.allCases)
    func everyStageAcceptsALiveGrantAndRecordsTheInitiator(stage: DelegationAuthority.Stage) async throws {
        try await Self.withStudy { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            let access = try await AuthContext.$current.withValue(Self.context(.delegatedDraft, delegationID: grant.id)) {
                try await authority.prepare(stage, operation: .edit)
            }
            let audit = try await Self.recheck(app, access, stage: stage, study: study)
            #expect(audit.actor.subject == "grantor")
            #expect(audit.executingClientID == "trove-draft-editor")
            #expect(audit.delegationID == grant.id)
            #expect(audit.initiator == grant.grantor)
        }
    }

    @Test(arguments: DelegationAuthority.Stage.allCases, Denial.allCases)
    func everyStageDeniesInvalidGrantsAndRemovedAuthority(stage: DelegationAuthority.Stage, denial: Denial) async throws {
        try await Self.withStudy(denial: denial) { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            await #expect(throws: ServerError.self) {
                let access = try await AuthContext.$current.withValue(Self.context(.delegatedDraft, delegationID: grant.id)) {
                    try await authority.prepare(stage, operation: .edit)
                }
                _ = try await Self.recheck(app, access, stage: stage, study: study)
            }
        }
    }

    /// A delegation acts with the grantor's current grants: a study editor's delegation edits until the grant ends, and
    /// a member without an editing grant only inspects.
    @Test
    func delegatedEditsFollowTheGrantorsEditGrant() async throws {
        try await Self.withStudy { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            let delegated = Self.context(.delegatedDraft, delegationID: grant.id)
            func recheck(_ operation: DraftPermission) async throws {
                let access = try await AuthContext.$current.withValue(delegated) { try await authority.prepare(.apply, operation: operation) }
                _ = try await Self.recheck(app, access, stage: .apply, study: study)
            }
            try await TeamFixtures.synchronize(subject: "grantor", paths: ["/Test Group/researcher", "/Test Group/study-editor"], on: app.db)
            try await recheck(.edit)
            try await recheck(.validate)
            try await TeamFixtures.synchronize(subject: "grantor", paths: ["/Test Group/researcher", "/Test Group/data-exporter"], on: app.db)
            try await recheck(.inspect)
            for operation in [DraftPermission.edit, .validate] {
                await #expect(throws: ServerError.self) { try await recheck(operation) }
            }
        }
    }

    @Test
    func preparedAccessIsBoundToOneStageAndExpires() async throws {
        try await Self.withStudy { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            let delegated = Self.context(.delegatedDraft, delegationID: grant.id)
            let admitted = try await AuthContext.$current.withValue(delegated) {
                try await authority.prepare(.admission, operation: .edit)
            }
            for stage in DelegationAuthority.Stage.allCases where stage != .admission {
                await #expect(throws: ServerError.self) {
                    _ = try await Self.recheck(app, admitted, stage: stage, study: study)
                }
            }
            let stale = DraftAccess(
                stage: .apply,
                principal: admitted.principal,
                operation: .edit,
                authority: admitted.authority,
                request: delegated,
                applicationRevision: nil,
                preparedAt: Date().addingTimeInterval(-(DelegationAuthority.freshness + 1))
            )
            await #expect(throws: ServerError.self) {
                _ = try await Self.recheck(app, stale, stage: .apply, study: study)
            }
        }
    }

    @Test
    func requestStagesRejectAnExpiredTokenAndOperationsOutsideThePreset() async throws {
        try await Self.withStudy { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            let expiring = Self.context(.delegatedDraft, delegationID: grant.id, tokenExpiresAt: Date().addingTimeInterval(-1))
            await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(expiring) {
                    _ = try await authority.prepare(.disclosure, operation: .inspect)
                }
            }
            let delegated = Self.context(.delegatedDraft, delegationID: grant.id)
            await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(delegated) {
                    _ = try await authority.prepare(.apply, operation: .publish)
                }
            }
            // A forged access value cannot widen the preset: the persisted grant is checked again.
            let prepared = try await AuthContext.$current.withValue(delegated) {
                try await authority.prepare(.apply, operation: .edit)
            }
            let widened = DraftAccess(
                stage: .apply,
                principal: prepared.principal,
                operation: .publish,
                authority: prepared.authority,
                request: delegated,
                applicationRevision: nil,
                preparedAt: Date()
            )
            await #expect(throws: ServerError.self) {
                _ = try await Self.recheck(app, widened, stage: .apply, study: study)
            }
        }
    }

    @Test
    func queuedExecutionUsesTheAdmittedPrincipalAndCurrentAuthority() async throws {
        try await Self.withStudy { app, _, study, grant in
            let authority = app.grove[AuthorizationService.self].delegation
            let principal = try DelegationAuthority.Principal(Self.context(.delegatedDraft, delegationID: grant.id))
            let queued = try await authority.prepareQueued(principal, operation: .edit, applicationRevision: "test-revision")
            #expect(queued.stage == .execution)
            let audit = try await Self.recheck(app, queued, stage: .execution, study: study)
            #expect(audit.actor == grant.grantor)
            #expect(audit.initiator == grant.grantor)
            #expect(audit.delegationID == grant.id)
            #expect(audit.applicationRevision == "test-revision")

            // A queued principal never applies, discloses or admits work without a request.
            for stage in DelegationAuthority.Stage.allCases where stage != .execution {
                let unbound = DraftAccess(
                    stage: stage,
                    principal: principal,
                    operation: .edit,
                    authority: queued.authority,
                    request: nil,
                    applicationRevision: nil,
                    preparedAt: Date()
                )
                await #expect(throws: ServerError.self) {
                    _ = try await Self.recheck(app, unbound, stage: stage, study: study)
                }
            }
            await #expect(throws: ServerError.self) {
                _ = try await authority.prepareQueued(principal, operation: .publish, applicationRevision: nil)
            }

            let owner = Self.context(.interactive)
            _ = try await AuthContext.$current.withValue(owner) {
                try await app.grove[DelegationService.self].revoke(studyID: study.requireId(), delegationID: grant.id)
            }
            await #expect(throws: ServerError.self) {
                let again = try await authority.prepareQueued(principal, operation: .edit, applicationRevision: nil)
                _ = try await Self.recheck(app, again, stage: .execution, study: study)
            }
        }
    }

    @Test(arguments: [Denial.disabled, .removedMembership, .unavailable])
    func queuedInteractiveWorkRequiresCurrentAuthority(denial: Denial) async throws {
        try await Self.withStudy(denial: denial) { app, _, study, _ in
            let authority = app.grove[AuthorizationService.self].delegation
            // The token that admitted the work still claims membership; queued execution ignores it.
            let principal = try DelegationAuthority.Principal(Self.context(.interactive))
            await #expect(throws: ServerError.self) {
                let queued = try await authority.prepareQueued(principal, operation: .edit, applicationRevision: nil)
                _ = try await Self.recheck(app, queued, stage: .execution, study: study)
            }
        }
    }

    @Test
    func principalsComeOnlyFromConsistentVerifiedContexts() {
        #expect(throws: ServerError.self) {
            _ = try DelegationAuthority.Principal(Self.context(.delegatedDraft))
        }
        #expect(throws: ServerError.self) {
            _ = try DelegationAuthority.Principal(Self.context(.interactive, delegationID: UUID()))
        }
        let unnamed = AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "grantor",
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole
        )
        #expect(throws: ServerError.self) {
            _ = try DelegationAuthority.Principal(unnamed)
        }
    }

    /// A live edit grant still reads only the draft: lists, counts and artifacts outside it stay denied
    /// and leave no disclosure record, and revocation denies the draft lists and artifacts it allowed.
    @Test
    func delegatedGrantsCannotReadListsCountsOrArtifactsOutsideTheDraft() async throws {
        try await Self.withStudy { app, keys, study, grant in
            let studyID = try study.requireId()
            let groupID = study.$group.id
            let component = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyID)
            let componentID = try component.requireId()
            // The grantor reads data and audit records directly; a delegated token reaches neither.
            try await TeamFixtures.grant(["/Test Group/admin", "/Test Group/data-reader", "/Test Group/audit-reader"], on: app.db, to: "grantor")
            let token = try await TestApp.signToken(keys: keys, subject: "grantor", roles: [TestApp.participantRole], clientID: "trove-draft-editor")
            let outside: [(HTTPMethod, String)] = [
                (.GET, "/groups"), (.GET, "/groups/\(groupID)"), (.GET, "/groups/\(groupID)/studies"),
                (.GET, "/studies/\(studyID)/enrollments"), (.GET, "/studies/\(studyID)/delegations"),
                (.GET, "/studies/\(studyID)/audit-events"), (.GET, "/studies/\(studyID)/invitation-codes"),
                (.GET, "/studies/\(studyID)/published"), (.GET, "/studies/\(studyID)/data"),
                (.GET, "/studies/\(studyID)/data/recordings/\(UUID())"), (.GET, "/participant/studies"),
                (.GET, "/participant/enrollments"), (.GET, "/studies/\(studyID)/collection-provider-capabilities")
            ]
            let before = try await Self.auditCount(app)
            for (method, path) in outside {
                try await app.test(method, apiBasePath + path, beforeRequest: { request in
                    request.bearerAuth(token)
                    request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
                }) { response in
                    #expect(response.status == .forbidden, "\(path)")
                    #expect(!response.body.string.contains(studyID.uuidString), "\(path)")
                }
            }
            #expect(try await Self.auditCount(app) == before)

            try await Self.expectDraftDisclosureAndRevocation(
                app, grant: grant, componentID: componentID, token: token, auditCountBeforeReads: before
            )
        }
    }
}


extension DelegationStageTests {
    private struct Operation {
        let method: HTTPMethod
        let path: String
        let body: [String: Any]

        init(_ method: HTTPMethod, _ path: String, _ body: [String: Any]) {
            self.method = method
            self.path = path
            self.body = body
        }
    }

    private static func withStudy(
        denial: Denial? = nil,
        _ body: (Application, JWTKeyCollection, Study, DelegationGrant) async throws -> Void
    ) async throws {
        let app = try await TestApp.makeApplication()
        do {
            let keys = try await TestApp.configureTesting(app, grantorAuthority: authority(denial: denial))
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let studyID = try study.requireId()
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "grantor")
            let expired = denial == .expired
            let grant = DelegationGrant(
                id: UUID(),
                studyID: studyID,
                groupID: try group.requireID(),
                grantorMembershipID: try await TeamFixtures.membership(of: "grantor", in: group.requireID(), on: app.db),
                grantor: .init(issuer: TestApp.researcherIssuer, subject: "grantor"),
                clientID: "trove-draft-editor",
                preset: .editStudyDraft,
                // Created after the grantor's membership began; an expired grant ends shortly after.
                createdAt: Date(),
                expiresAt: Date().addingTimeInterval(expired ? 0.05 : 600)
            )
            try await app.db.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                _ = try await app.grove[StudyRepository.self].lockStudy(id: studyID, on: transaction)
                try await DelegationRepository.create(grant, on: transaction)
                if denial == .revoked {
                    _ = try await DelegationRepository.revoke(grant, at: Date(), on: transaction)
                }
            }
            if denial == .removedMembership {
                try await TeamFixtures.removeMembership(from: group.requireID(), on: app.db, of: "grantor")
            }
            try await Task.sleep(for: .milliseconds(expired ? 100 : 0))
            try await body(app, keys, study, grant)
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }

    private static func expectDraftDisclosureAndRevocation(
        _ app: Application,
        grant: DelegationGrant,
        componentID: UUID,
        token: String,
        auditCountBeforeReads: Int
    ) async throws {
        let studyID = grant.studyID
        let draft: [String] = [
            "/studies/\(studyID)/components", "/studies/\(studyID)/components/questionnaire/\(componentID)"
        ]
        for path in draft {
            try await app.test(.GET, apiBasePath + path, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
            }) { response in
                #expect(response.status == .ok, "\(path)")
            }
        }
        let disclosed = try await Self.auditCount(app)
        #expect(disclosed == auditCountBeforeReads + draft.count)

        _ = try await AuthContext.$current.withValue(Self.context(.interactive)) {
            try await app.grove[DelegationService.self].revoke(studyID: studyID, delegationID: grant.id)
        }
        let revoked = try await Self.auditCount(app)
        for path in draft {
            try await app.test(.GET, apiBasePath + path, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
            }) { response in
                #expect(response.status == .forbidden, "\(path)")
                #expect(!response.body.string.contains(componentID.uuidString), "\(path)")
            }
        }
        #expect(try await Self.auditCount(app) == revoked)
    }

    private static func auditCount(_ app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events").first())
        return try row.decode(column: "count", as: Int.self)
    }

    private static func operations(studyID: UUID, groupID: UUID) -> [Operation] {
        let export: [String: Any] = ["requestId": UUID().uuidString, "versions": ["schema": 1]]
        return [
            .init(.POST, "/studies/\(studyID)/exports", export),
            .init(.POST, "/studies/\(studyID)/exports/\(UUID())/execution", [:]),
            .init(.GET, "/studies/\(studyID)/exports/\(UUID())/download", [:]),
            .init(.POST, "/studies/\(studyID)/exports/\(UUID())/browser-downloads", [:]),
            .init(.POST, "/studies/\(studyID)/invitation-codes", ["count": 1]),
            .init(.DELETE, "/studies/\(studyID)/invitation-codes/\(UUID())", [:]),
            .init(.POST, "/participant/studies/\(studyID)/enrollments", [:]),
            .init(.GET, "/studies/\(studyID)/participants", [:]),
            .init(.POST, "/studies/\(studyID)/tasks/\(UUID())/excusal", [:]),
            .init(.POST, "/studies/\(studyID)/publish", ["validationId": UUID().uuidString]),
            .init(.POST, "/studies/\(studyID)/lifecycle-transitions", ["action": "pause"]),
            .init(.POST, "/studies/\(studyID)/delegations", ["clientId": "trove-draft-editor", "preset": "editStudyDraft"]),
            .init(.POST, "/studies/\(studyID)/components/\(UUID())/language-approvals", [:]),
            .init(.POST, "/groups/\(groupID)/inference-connections", ["routeId": "registered", "label": "Draft"]),
            .init(.POST, "/groups/\(groupID)/inference-connections/\(UUID())/rotate-credential", ["credential": "synthetic-key"]),
            .init(.POST, "/groups/\(groupID)/inference-connections/\(UUID())/policy-approvals", [:]),
            .init(.GET, "/platform/inference/credentials", [:])
        ]
    }

    private static func verifyNoOperationSideEffects(_ app: Application, study: Study) async throws {
        let studyID = try study.requireId()
        let sql = try #require(app.db as? any SQLDatabase)
        for table in ["study_export_jobs", "invitation_codes", "enrollments", "study_delegations", "inference_connections"] {
            let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM \(ident: table)").first())
            #expect(try row.decode(column: "count", as: Int.self) == (table == "study_delegations" ? 1 : 0), "\(table)")
        }
        #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
    }

    /// A live edit grant whose grantor holds every study role still cannot export, enroll, send invitations,
    /// publish, change the lifecycle, excuse tasks, delegate further or administer credentials through any route.
    @Test
    func delegatedGrantsCannotExportEnrollOrSendInvitations() async throws {
        try await Self.withStudy { app, keys, study, grant in
            let studyID = try study.requireId()
            let groupID = study.$group.id
            let paths = [
                "/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator", "/Test Group/audit-reader",
                "/Test Group/study-editor"
            ]
            try await TeamFixtures.grant(paths, on: app.db, to: "grantor")
            let token = try await TestApp.signToken(keys: keys, subject: "grantor", roles: [TestApp.participantRole], clientID: "trove-draft-editor")
            let operations = Self.operations(studyID: studyID, groupID: groupID)
            let before = try await Self.auditCount(app)
            for operation in operations {
                try await app.test(operation.method, apiBasePath + operation.path, beforeRequest: { request in
                    request.bearerAuth(token)
                    request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
                    request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                    if operation.method != .GET && operation.method != .DELETE {
                        try request.encodeJSONBody(operation.body)
                    }
                }) { response in
                    #expect(response.status == .forbidden, "\(operation.method) \(operation.path)")
                    #expect(!response.body.string.contains(studyID.uuidString), "\(operation.path)")
                }
            }
            #expect(try await Self.auditCount(app) == before)
            try await Self.verifyNoOperationSideEffects(app, study: study)
        }
    }
}
