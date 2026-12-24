//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import JWTKit
import Testing
@testable import TroveServer
import VaporTesting


struct DelegationAuthorizationTests {
    enum Denial: CaseIterable, Sendable {
        case expired, revoked, wrongClient, wrongStudy, wrongSubject, disabled, removedMembership, readdedMembership, unavailable
    }

    private var validAuthority: GrantorAuthorityProvider {
        .init { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: []
            )
        }
    }

    @Test(arguments: [nil, "unregistered-client", "trove-dev-cli"] as [String?])
    func missingUnknownAndDevelopmentClientsAreRejected(clientID: String?) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
            let token = try await TestApp.signToken(keys: keys, roles: [], groups: [], clientID: clientID)
            try await app.test(.GET, "\(apiBasePath)/groups", beforeRequest: { request in
                request.bearerAuth(token)
            }) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test
    func delegatedClientCannotEscapeThroughRoleClaimsOrOmittingGrant() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
            let token = try await TestApp.signToken(
                keys: keys,
                roles: [TestApp.participantRole],
                groups: ["/Test Group/admin"],
                clientID: "trove-draft-editor"
            )
            let studyID = UUID()
            let paths: [(HTTPMethod, String)] = [
                (.GET, "/groups"), (.GET, "/participant/profile"), (.GET, "/studies/\(studyID)/enrollments"),
                (.GET, "/studies/\(studyID)/audit-events"), (.GET, "/studies/\(studyID)/published"),
                (.GET, "/studies/\(studyID)/invitation-codes"), (.POST, "/studies/\(studyID)/publish"),
                (.GET, "/studies/\(studyID)/delegations"), (.POST, "/studies/\(studyID)/delegations"),
                (.POST, "/studies/\(studyID)/delegations/\(UUID())/revoke"),
                (.POST, "/studies/\(studyID)/components/\(UUID())/language-approvals"),
                (.POST, "/studies/\(studyID)/components/\(UUID())/language-approvals/\(UUID())/revoke"),
                (.DELETE, "/studies/\(studyID)")
            ]
            for (method, path) in paths {
                for includeGrant in [false, true] {
                    try await app.test(method, apiBasePath + path, beforeRequest: { request in
                        request.bearerAuth(token)
                        if includeGrant { request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: UUID().uuidString) }
                    }) { response in
                        #expect(response.status == .forbidden)
                    }
                }
            }
            try await app.test(.GET, "\(apiBasePath)/studies/\(studyID)", beforeRequest: { request in
                request.bearerAuth(token)
            }) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    @Test
    func persistedRevocationInvalidatesAlreadyPreparedAccess() async throws {
        let app = try await TestApp.makeApplication()
        do {
            let keys = try await TestApp.configureTesting(app, grantorAuthority: validAuthority)
            let group = try await GroupFixtures.createGroup(on: app.db)
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "grantor")
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let studyID = try study.requireId()
            let owner = context(clientAccess: .interactive)
            let service = app.grove[DelegationService.self]
            let authorization = app.grove[AuthorizationService.self]
            let repository = app.grove[StudyRepository.self]
            let grant = try await AuthContext.$current.withValue(owner) {
                try await service.create(
                    studyID: studyID,
                    clientID: "trove-draft-editor",
                    preset: .editStudyDraft,
                    expiresAt: Date().addingTimeInterval(300)
                )
            }
            let token = try await signDelegatedToken(keys: keys, grant: grant)
            try await expectDelegatedHTTPReadAndEdit(app: app, token: token, grant: grant, revision: study.draftRevision)
            let delegated = context(clientAccess: .delegatedDraft, delegationID: grant.id)
            let prepared = try await AuthContext.$current.withValue(delegated) {
                try await authorization.delegation.prepare(.apply, operation: .edit)
            }
            try await app.db.transaction { transaction in
                let locked = try await repository.lockStudy(id: studyID, on: transaction)
                let audit = try await authorization.delegation.recheck(prepared, stage: .apply, study: locked, on: transaction)
                #expect(audit.delegationID == grant.id)
                #expect(audit.initiator?.subject == owner.subject)
            }
            let revoked = try await revoke(grant, with: service, as: owner)
            #expect(revoked.revokedAt != nil)
            await #expect(throws: ServerError.self) {
                try await app.db.transaction { transaction in
                    let locked = try await repository.lockStudy(id: studyID, on: transaction)
                    _ = try await authorization.delegation.recheck(prepared, stage: .apply, study: locked, on: transaction)
                }
            }
            let repeated = try await revoke(grant, with: service, as: owner)
            #expect(repeated.revokedAt == revoked.revokedAt)
            try await expectRevokedHTTPReadDenied(app: app, token: token, grant: grant)
            try await expectRevocationPersistsAfterRestart(app: app, token: token, grant: revoked)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }

    @Test(arguments: Denial.allCases)
    func invalidGrantOrCurrentAuthorityCannotChangeStudy(denial: Denial) async throws {
        let app = try await TestApp.makeApplication()
        do {
            _ = try await TestApp.configureTesting(app, grantorAuthority: .init { actor in
                if denial == .unavailable { throw ServerError.forbidden }
                return .init(
                    issuer: actor.issuer,
                    subject: actor.subject,
                    enabled: denial != .disabled
                )
            })
            let group = try await GroupFixtures.createGroup(on: app.db)
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "grantor")
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let other = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let grant = DelegationGrant(
                id: UUID(),
                studyID: try study.requireId(),
                groupID: try group.requireID(),
                grantorMembershipID: try await TeamFixtures.membership(of: "grantor", in: group.requireID(), on: app.db),
                grantor: context(clientAccess: .interactive).auditContext.actor,
                clientID: "trove-draft-editor",
                preset: .editStudyDraft,
                // Created after the grantor's membership began; an expired grant ends shortly after.
                createdAt: Date(),
                expiresAt: Date().addingTimeInterval(denial == .expired ? 0.05 : 300),
                revokedAt: denial == .revoked ? Date() : nil
            )
            let repository = app.grove[StudyRepository.self]
            try await persist(grant, study: study, app: app)
            try await Task.sleep(for: .milliseconds(denial == .expired ? 100 : 0))
            try await updateFixtureMembership(denial, group: group.requireId(), app: app)
            let actor = context(
                clientAccess: .delegatedDraft,
                delegationID: grant.id,
                subject: denial == .wrongSubject ? "someone-else" : "grantor",
                clientID: denial == .wrongClient ? "another-client" : "trove-draft-editor"
            )
            let target = denial == .wrongStudy ? other : study
            try await expectMutationDenied(app: app, context: actor, study: target)
            let unchanged = try #require(try await repository.find(id: target.requireId()))
            #expect(unchanged.icon == target.icon)
            #expect(unchanged.draftRevision == target.draftRevision)
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }

    private func updateFixtureMembership(_ denial: Denial, group: UUID, app: Application) async throws {
        guard denial == .readdedMembership || denial == .removedMembership else {
            return
        }
        try await TeamFixtures.removeMembership(from: group, on: app.db, of: "grantor")
        if denial == .readdedMembership {
            try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "grantor")
        }
    }

    private func expectMutationDenied(app: Application, context: AuthContext, study: Study) async throws {
        let authorization = app.grove[AuthorizationService.self]
        let repository = app.grove[StudyRepository.self]
        await #expect(throws: ServerError.self) {
            try await AuthContext.$current.withValue(context) {
                let access = try await authorization.delegation.prepare(.apply, operation: .edit)
                try await app.db.transaction { transaction in
                    let locked = try await repository.lockStudy(id: study.requireId(), on: transaction)
                    _ = try await authorization.delegation.recheck(access, stage: .apply, study: locked, on: transaction)
                    locked.icon = "forbidden-change"
                    try await repository.advanceDraftRevision(locked, on: transaction)
                }
            }
        }
    }

    private func expectDelegatedHTTPReadAndEdit(
        app: Application, token: String, grant: DelegationGrant, revision: UUID, icon: String = "delegated-edit"
    ) async throws {
        try await app.test(.GET, "\(apiBasePath)/studies/\(grant.studyID)", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
        }) { response in
            #expect(response.status == .ok)
            #expect(response.headers[.cacheControl] == ["no-store"])
        }
        try await app.test(.PATCH, "\(apiBasePath)/studies/\(grant.studyID)", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision.uuidString)\"")
            request.headers.contentType = .json
            request.body = .init(string: "{\"icon\":\"\(icon)\"}")
        }) { response in
            #expect(response.status == .ok)
        }
        let stored = try #require(try await app.grove[StudyRepository.self].find(id: grant.studyID))
        #expect(stored.icon == icon)
        #expect(stored.draftRevision != revision)
    }

    private func expectRevokedHTTPReadDenied(app: Application, token: String, grant: DelegationGrant) async throws {
        try await app.test(.GET, "\(apiBasePath)/studies/\(grant.studyID)", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
        }) { response in
            #expect(response.status == .forbidden)
        }
    }

    private func context(
        clientAccess: KeycloakClientPolicy.Access,
        delegationID: UUID? = nil,
        subject: String = "grantor",
        clientID: String? = nil
    ) -> AuthContext {
        .init(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "grantor@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: clientID ?? (clientAccess == .interactive ? "trove-cli" : "trove-draft-editor"),
            clientAccess: clientAccess,
            delegationID: delegationID
        )
    }
}

extension DelegationAuthorizationTests {
    private func persist(_ grant: DelegationGrant, study: Study, app: Application) async throws {
        try await app.db.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            _ = try await app.grove[StudyRepository.self].lockStudy(id: study.requireId(), on: transaction)
            try await DelegationRepository.create(grant, on: transaction)
            if let revokedAt = grant.revokedAt {
                _ = try await DelegationRepository.revoke(grant, at: revokedAt, on: transaction)
            }
        }
    }

    private func revoke(_ grant: DelegationGrant, with service: DelegationService, as owner: AuthContext) async throws -> DelegationGrant {
        try await AuthContext.$current.withValue(owner) {
            try await service.revoke(studyID: grant.studyID, delegationID: grant.id)
        }
    }

    private func signDelegatedToken(keys: JWTKeyCollection, grant: DelegationGrant) async throws -> String {
        try await TestApp.signToken(
            keys: keys,
            subject: grant.grantor.subject,
            roles: [TestApp.participantRole],
            groups: ["/Test Group/admin"],
            clientID: "trove-draft-editor"
        )
    }

    private func expectRevocationPersistsAfterRestart(app: Application, token: String, grant: DelegationGrant) async throws {
        let edited = try #require(try await app.grove[StudyRepository.self].find(id: grant.studyID))
        let revision = edited.draftRevision
        try await TestDatabase.withRestartedApplication(app) { restarted in
            try await configureServices(
                for: restarted,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: restarted),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: validAuthority
            )
            _ = try await TestApp.configureTransport(for: restarted)
            let persistedGrant = try await restarted.db.transaction {
                try await DelegationRepository.find(id: grant.id, studyID: grant.studyID, on: $0)
            }
            let persisted = try #require(persistedGrant)
            let revokedAt = try #require(persisted.revokedAt)
            #expect(revokedAt == grant.revokedAt)
            #expect(persisted.expiresAt == grant.expiresAt)
            try await expectRevokedHTTPReadDenied(app: restarted, token: token, grant: grant)
            try await restarted.test(.PATCH, "\(apiBasePath)/studies/\(grant.studyID)", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grant.id.uuidString)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision.uuidString)\"")
                request.headers.contentType = .json
                request.body = .init(string: "{\"icon\":\"invalid-post-restart-edit\"}")
            }) { response in
                #expect(response.status == .forbidden)
            }
            let stored = try #require(try await restarted.grove[StudyRepository.self].find(id: grant.studyID))
            #expect(stored.icon == "delegated-edit")
            #expect(stored.draftRevision == revision)
            try await expectFreshGrantWorksAfterRestart(app: restarted, token: token, grant: grant, revision: revision)
        }
    }

    private func expectFreshGrantWorksAfterRestart(app: Application, token: String, grant: DelegationGrant, revision: UUID) async throws {
        let owner = context(clientAccess: .interactive)
        let service = app.grove[DelegationService.self]
        let fresh = try await AuthContext.$current.withValue(owner) {
            try await service.create(
                studyID: grant.studyID,
                clientID: grant.clientID,
                preset: .editStudyDraft,
                expiresAt: grant.expiresAt
            )
        }
        #expect(fresh.id != grant.id)
        try await expectDelegatedHTTPReadAndEdit(app: app, token: token, grant: fresh, revision: revision, icon: "post-restart-edit")
    }
}
