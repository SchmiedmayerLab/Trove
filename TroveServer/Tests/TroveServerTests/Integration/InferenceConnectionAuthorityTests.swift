// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Grove
import Synchronization
import Testing
@testable import TroveServer


struct InferenceConnectionAuthorityTests {
    private struct Scenario: Sendable {
        let permission: InferenceConnectionAccess.Permission
        let tokenGroups: [String]
        let liveGroups: [String]
        let allowed: Bool
        var liveEnabled = true
        var tokenSubject = "investigator"
        var liveSubject = "investigator"
        var liveIssuer = "https://identity.example/realm"
        var groupName = "Inference"
        var unboundLiveGroups: [String] = []
        var replacementLiveGroups: [String] = []
    }

    @Test(arguments: [
        Scenario(permission: .readMetadata, tokenGroups: ["/Inference/researcher"], liveGroups: ["/Inference/researcher"], allowed: true),
        Scenario(permission: .manageCredentials, tokenGroups: ["/Inference/admin"], liveGroups: ["/Inference/admin"], allowed: true),
        Scenario(permission: .manageCredentials, tokenGroups: ["/Inference/admin"], liveGroups: ["/Inference/researcher"], allowed: false),
        Scenario(permission: .manageCredentials, tokenGroups: ["/Inference/researcher"], liveGroups: ["/Inference/admin"], allowed: false),
        Scenario(permission: .manageCredentials, tokenGroups: ["/Inference/admin"], liveGroups: ["/Other/admin"], allowed: false),
        Scenario(permission: .checkConnection, tokenGroups: ["/Inference/admin"], liveGroups: ["/Inference/admin"], allowed: true),
        Scenario(permission: .approvePolicy, tokenGroups: ["/Inference/admin"], liveGroups: ["/Inference/admin"], allowed: false),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            liveGroups: ["/Inference/admin"],
            allowed: false
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            allowed: false
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            liveGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            allowed: true
        ),
        Scenario(
            permission: .manageCredentials,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin"],
            allowed: false,
            unboundLiveGroups: ["/Inference/admin"]
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            liveGroups: ["/Inference/admin", "/Inference/principal-investigator"],
            allowed: false,
            replacementLiveGroups: ["/Inference/principal-investigator"]
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin"],
            allowed: false,
            liveEnabled: false
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin"],
            allowed: false,
            liveSubject: "different-user"
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin"],
            allowed: false,
            liveIssuer: "https://other.example/realm"
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Inference/admin"],
            liveGroups: ["/Inference/admin"],
            allowed: false,
            tokenSubject: "caf\u{00e9}",
            liveSubject: "cafe\u{0301}"
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Caf\u{00e9}/admin", "/Caf\u{00e9}/principal-investigator"],
            liveGroups: ["/Caf\u{00e9}/admin", "/Caf\u{00e9}/principal-investigator"],
            allowed: true,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Cafe\u{0301}/researcher"],
            liveGroups: ["/Caf\u{00e9}/researcher"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .readMetadata,
            tokenGroups: ["/Caf\u{00e9}/researcher"],
            liveGroups: ["/Cafe\u{0301}/researcher"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .manageCredentials,
            tokenGroups: ["/Caf\u{00e9}/researcher", "/Cafe\u{0301}/admin"],
            liveGroups: ["/Caf\u{00e9}/admin"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .manageCredentials,
            tokenGroups: ["/Caf\u{00e9}/admin"],
            liveGroups: ["/Cafe\u{0301}/admin", "/Caf\u{00e9}/researcher"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Caf\u{00e9}/admin", "/Cafe\u{0301}/principal-investigator"],
            liveGroups: ["/Caf\u{00e9}/admin", "/Caf\u{00e9}/principal-investigator"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        ),
        Scenario(
            permission: .approvePolicy,
            tokenGroups: ["/Caf\u{00e9}/admin", "/Caf\u{00e9}/principal-investigator"],
            liveGroups: ["/Caf\u{00e9}/admin", "/Cafe\u{0301}/principal-investigator"],
            allowed: false,
            groupName: "Caf\u{00e9}"
        )
    ])
    private func tokenAndLiveAuthorityMustAgree(_ scenario: Scenario) async throws {
        let actor = Self.actor(groups: scenario.tokenGroups, subject: scenario.tokenSubject)
        let groupID = UUID()
        let replacementID = UUID()
        let memberships = scenario.liveGroups.map { path in
            let parentID = if scenario.unboundLiveGroups.contains(path) {
                UUID?.none
            } else {
                scenario.replacementLiveGroups.contains(path) ? replacementID : groupID
            }
            return GrantorAuthority.GroupMembership(path: path, parentID: parentID)
        }
        let service = AuthorizationService(grantorAuthority: .init { _ in
            .init(
                issuer: scenario.liveIssuer,
                subject: scenario.liveSubject,
                enabled: scenario.liveEnabled,
                roles: [TestApp.researcherRole],
                groupMemberships: memberships
            )
        })
        try await TestApp.withApp { app, _ in
            try await GroupFixtures.createGroup(on: app.db, id: groupID, name: scenario.groupName)
            let access = try await AuthContext.$current.withValue(actor) {
                try await service.prepareInferenceConnectionAccess(scenario.permission, groupID: groupID)
            }
            if scenario.allowed {
                let audit = try await app.db.transaction {
                    try await service.authorizeInferenceConnection(access, permission: scenario.permission, groupID: groupID, on: $0)
                }
                #expect(audit.actor.subject == actor.subject)
                #expect(audit.correlationID == actor.auditContext.correlationID)
            } else {
                await #expect {
                    try await app.db.transaction {
                        try await service.authorizeInferenceConnection(access, permission: scenario.permission, groupID: groupID, on: $0)
                    }
                } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
        }
    }
}


extension InferenceConnectionAuthorityTests {
    @Test
    func delegationAndExpiredTokensCannotPrepareAccess() async throws {
        let teamID = UUID()
        let groups = ["/Inference/admin"]
        let actors = [
            Self.actor(groups: groups, clientAccess: .delegatedDraft, delegationID: UUID()),
            Self.actor(groups: groups, delegationID: UUID()),
            Self.actor(groups: groups, expiresAt: .distantPast),
            Self.actor(groups: groups, expiresAt: nil)
        ]
        let calls = Mutex(0)
        let authority = Self.service(for: groups.map { .init(path: $0, parentID: teamID) }).grantorAuthority
        let service = AuthorizationService(grantorAuthority: .init { identity in
            calls.withLock { $0 += 1 }
            return try await authority.fetch(identity)
        })
        for actor in actors {
            await #expect {
                try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: teamID)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
        #expect(calls.withLock { $0 } == 0)
        _ = try await Self.prepare(service, actor: Self.actor(groups: groups), permission: .manageCredentials, teamID: teamID)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test
    func preparedAccessIsBoundToGroupPermissionAndTransaction() async throws {
        let groupID = UUID()
        let otherID = UUID()
        let groupPaths = ["/Inference/admin", "/Inference/principal-investigator"]
        let otherPath = "/Other/admin"
        let actor = Self.actor(groups: groupPaths + [otherPath])
        let service = Self.service(for: groupPaths.map { .init(path: $0, parentID: groupID) } + [.init(path: otherPath, parentID: otherID)])
        try await TestApp.withApp { app, _ in
            try await GroupFixtures.createGroup(on: app.db, id: groupID, name: "Inference")
            try await GroupFixtures.createGroup(on: app.db, id: otherID, name: "Other")
            let access = try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: groupID)
            let matched = try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(matched.actor == actor.auditContext.actor)
            await #expect(throws: AuditError.transactionRequired) {
                try await service.authorizeInferenceConnection(access, permission: .manageCredentials, groupID: groupID, on: app.db)
            }
            let mismatches: [(InferenceConnectionAccess.Permission, UUID)] = [
                (.approvePolicy, groupID), (.manageCredentials, otherID), (.checkConnection, groupID)
            ]
            for (permission, target) in mismatches {
                let fresh = try await Self.prepare(service, actor: actor, permission: permission, teamID: target)
                let accepted = try await Self.authorize(service, access: fresh, permission: permission, teamID: target, database: app.db)
                #expect(accepted.actor == actor.auditContext.actor)
                await #expect {
                    try await Self.authorize(service, access: access, permission: permission, teamID: target, database: app.db)
                } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
        }
    }

    @Test
    func preparedAccessCannotOutliveTheToken() async throws {
        let groupID = UUID()
        let groups = ["/Inference/admin"]
        let service = Self.service(for: groups.map { .init(path: $0, parentID: groupID) })
        try await TestApp.withApp { app, _ in
            try await GroupFixtures.createGroup(on: app.db, id: groupID, name: "Inference")
            let expiry = Date().addingTimeInterval(3)
            let actor = Self.actor(groups: groups, expiresAt: expiry)
            let access = try await Self.prepare(service, actor: actor, permission: .manageCredentials, teamID: groupID)
            let before = try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(before.actor == actor.auditContext.actor)
            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.02))
            try #require(Date() >= expiry)
            await #expect {
                try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: groupID, database: app.db)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            let renewed = try await Self.prepare(service, actor: Self.actor(groups: groups), permission: .manageCredentials, teamID: groupID)
            let after = try await Self.authorize(service, access: renewed, permission: .manageCredentials, teamID: groupID, database: app.db)
            #expect(after.actor == actor.auditContext.actor)
        }
    }
}


extension InferenceConnectionAuthorityTests {
    private static func service(for memberships: [GrantorAuthority.GroupMembership], role: String = TestApp.researcherRole) -> AuthorizationService {
        AuthorizationService(grantorAuthority: .init { identity in
            .init(
                issuer: identity.issuer, subject: identity.subject, enabled: true, roles: [role], groupMemberships: memberships
            )
        })
    }

    private static func prepare(
        _ service: AuthorizationService, actor: AuthContext, permission: InferenceConnectionAccess.Permission, teamID: UUID
    ) async throws -> InferenceConnectionAccess {
        try await AuthContext.$current.withValue(actor) {
            try await service.prepareInferenceConnectionAccess(permission, groupID: teamID)
        }
    }

    private static func authorize(
        _ service: AuthorizationService,
        access: InferenceConnectionAccess,
        permission: InferenceConnectionAccess.Permission,
        teamID: UUID,
        database: any Database
    ) async throws -> AuditEvent.Context {
        try await database.transaction {
            try await service.authorizeInferenceConnection(access, permission: permission, groupID: teamID, on: $0)
        }
    }

    private static func verifyAccess(teamID: UUID, liveParentID: UUID, paths: [String], study: Study, on database: any Database) async throws {
        let service = service(for: paths.map { .init(path: $0, parentID: liveParentID) })
        let context = Self.actor(groups: paths)
        let (connection, hosted) = try await AuthContext.$current.withValue(context) {
            let connection = try await service.prepareInferenceConnectionAccess(.approvePolicy, groupID: teamID)
            let hosted = try await service.delegation.prepare(.admission, operation: .edit, requireLiveAuthority: true)
            return (connection, hosted)
        }
        let checkConnection: @Sendable () async throws -> AuditEvent.Context = {
            try await database.transaction {
                try await service.authorizeInferenceConnection(connection, permission: .approvePolicy, groupID: teamID, on: $0)
            }
        }
        let checkHosted: @Sendable () async throws -> AuditEvent.Context = {
            try await database.transaction {
                try await service.delegation.recheck(hosted, stage: .admission, study: study, on: $0, requireStableTeamIdentity: true)
            }
        }
        for check in [checkConnection, checkHosted] {
            if liveParentID == teamID {
                #expect(try await check().actor == context.auditContext.actor)
            } else {
                await #expect { try await check() } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
        }
    }

    private static func actor(
        groups: [String],
        tokenRole: String = TestApp.researcherRole,
        researcherRole: String = TestApp.researcherRole,
        subject: String = "investigator",
        clientAccess: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        expiresAt: Date? = .distantFuture
    ) -> AuthContext {
        .init(
            issuer: "https://identity.example/realm",
            subject: subject,
            email: "",
            roles: [tokenRole],
            groups: groups,
            researcherRole: researcherRole,
            participantRole: "participant",
            executingClientID: "inference-test",
            clientAccess: clientAccess,
            delegationID: delegationID,
            tokenExpiresAt: expiresAt
        )
    }
}


extension InferenceConnectionAuthorityTests {
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func hostedAndCredentialAccessRequireExactRealmRole(tokenMatches: Bool, liveMatches: Bool) async throws {
        let role = "r\u{e9}search"
        let alias = "re\u{301}search"
        let team = UUID()
        let paths = ["/Inference/admin"]
        let context = Self.actor(groups: paths, tokenRole: tokenMatches ? role : alias, researcherRole: role)
        let service = Self.service(for: paths.map { .init(path: $0, parentID: team) }, role: liveMatches ? role : alias)
        try await TestApp.withApp { app, _ in
            try await GroupFixtures.createGroup(on: app.db, id: team, name: "Inference")
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: team)
            let credential: @Sendable () async throws -> AuditEvent.Context = {
                let access = try await Self.prepare(service, actor: context, permission: .manageCredentials, teamID: team)
                return try await Self.authorize(service, access: access, permission: .manageCredentials, teamID: team, database: app.db)
            }
            let hosted: @Sendable () async throws -> AuditEvent.Context = {
                let access = try await service.delegation.prepare(.admission, operation: .edit, requireLiveAuthority: true, context: context)
                return try await app.db.transaction {
                    try await service.delegation.recheck(access, stage: .admission, study: study, on: $0, requireStableTeamIdentity: true)
                }
            }
            for check in [credential, hosted] {
                if tokenMatches && liveMatches {
                    #expect(try await check().actor == context.auditContext.actor)
                } else {
                    await #expect { try await check() } throws: { ($0 as? ServerError)?.status == .forbidden }
                }
            }
        }
    }

    @Test
    func replacedTeamCannotUseHistoricalInferenceAuthority() async throws {
        let original = KeycloakGroup(id: UUID(), name: "Inference")
        let replacement = KeycloakGroup(id: UUID(), name: original.name)
        let paths = ["/Inference/admin", "/Inference/principal-investigator"]
        try await TestApp.withApp { app, _ in
            let groups = app.grove[GroupService.self]
            try await groups.syncGroups(from: [original])
            try await groups.syncGroups(from: [original])
            let historical = try #require(try await Group.find(original.id, on: app.db))
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: original.id)
            try await Self.verifyAccess(teamID: original.id, liveParentID: original.id, paths: paths, study: study, on: app.db)

            try await groups.syncGroups(from: [])
            #expect(try await groups.syncGroups(from: [replacement]) == [replacement.id])
            #expect(try await groups.syncGroups(from: [replacement]) == [replacement.id])
            let retained = try #require(try await Group.find(original.id, on: app.db))
            #expect(retained.name == historical.name)
            #expect(retained.updatedAt == historical.updatedAt)
            #expect(try await Group.find(replacement.id, on: app.db) == nil)
            #expect(try await Study.find(study.requireId(), on: app.db)?.$group.id == original.id)
            try await Self.verifyAccess(teamID: original.id, liveParentID: replacement.id, paths: paths, study: study, on: app.db)
        }
    }

    @Test(arguments: [false, true])
    func renamePreservesTeamAndStudyAndFreesOnlyThePreviousName(replacementFirst: Bool) async throws {
        let original = KeycloakGroup(id: UUID(), name: "Inference")
        let renamed = KeycloakGroup(id: original.id, name: "Renamed")
        let occupied = KeycloakGroup(id: UUID(), name: "Occupied")
        let replacement = KeycloakGroup(id: UUID(), name: original.name)
        try await TestApp.withApp { app, _ in
            let groups = app.grove[GroupService.self]
            #expect(try await groups.syncGroups(from: [original, occupied]).isEmpty)
            let historical = try #require(try await Group.find(original.id, on: app.db))
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: original.id)
            let collision = KeycloakGroup(id: original.id, name: occupied.name)
            #expect(try await groups.syncGroups(from: [collision]) == [original.id])
            #expect(try await Group.find(original.id, on: app.db)?.name == original.name)

            let snapshot = replacementFirst ? [replacement, renamed] : [renamed, replacement]
            #expect(try await groups.syncGroups(from: snapshot).isEmpty)
            let renamedRow = try #require(try await Group.find(original.id, on: app.db))
            #expect(renamedRow.name == renamed.name)
            #expect(renamedRow.createdAt == historical.createdAt)
            #expect(renamedRow.icon == historical.icon)
            #expect(try await groups.syncGroups(from: snapshot).isEmpty)
            #expect(try await Group.find(original.id, on: app.db)?.updatedAt == renamedRow.updatedAt)
            #expect(try await Group.find(replacement.id, on: app.db)?.name == original.name)
            #expect(try await Study.find(study.requireId(), on: app.db)?.$group.id == original.id)
            let paths = ["/Renamed/admin", "/Renamed/principal-investigator"]
            try await Self.verifyAccess(teamID: original.id, liveParentID: original.id, paths: paths, study: study, on: app.db)
        }
    }
}
