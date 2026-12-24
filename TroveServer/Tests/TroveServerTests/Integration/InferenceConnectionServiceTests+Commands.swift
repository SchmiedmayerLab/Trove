// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


extension InferenceConnectionServiceTests {
    private static func rotateAndReplay(
        group: UUID, connection: UUID, replacement: Data, service: InferenceConnectionService, authentication: CredentialEncryption
    ) async throws {
        let request = UUID()
        let target = InferenceConnectionService.CredentialTarget.rotate(connectionID: connection)
        let rotated = try await service.writeCredential(
            groupID: group, target: target, credential: replacement, requestID: request, authentication: authentication
        )
        try await service.disable(groupID: group, connectionID: connection)
        let replay = try await service.writeCredential(
            groupID: group, target: target, credential: replacement, requestID: request, authentication: authentication
        )
        #expect(rotated.credentialRevision != nil && replay.credentialRevision == rotated.credentialRevision)
        #expect(replay.status == .awaitingApproval && replay.disabledAt == nil && replay.lastFour == "tion")
        #expect(try await service.metadata(groupID: group, connectionID: connection).status == .disabled)
    }

    private static func advanceCredentialRoute(on sql: any SQLDatabase, digest: String) async throws {
        try await sql.raw("""
            UPDATE inference_route_registrations SET generation = 2, evidence_sha256 = \(bind: digest)
            WHERE route_id = 'registered' AND generation = 1
            """)
            .run()
    }

    private static func expectUnfinishedCommand(on sql: any SQLDatabase) async throws {
        let commands = try await sql.raw("SELECT receipt FROM inference_credential_commands").all()
        try #require(commands.count == 1)
        try #require(try commands[0].decode(column: "receipt", as: String?.self) == nil)
    }

    static func credentialRowCounts(on sql: any SQLDatabase) async throws -> [Int] {
        let query: SQLQueryString = """
            SELECT (SELECT COUNT(*) FROM inference_connections) AS connections,
                (SELECT COUNT(*) FROM inference_credential_commands) AS commands,
                (SELECT COUNT(*) FROM inference_credential_versions) AS versions
            """
        let row = try #require(try await sql.raw(query).first())
        return try ["connections", "commands", "versions"].map { try row.decode(column: $0, as: Int.self) }
    }

    static func rejectCredentialTargetUpdates(on sql: any SQLDatabase) async throws {
        let postgres = sql.dialect.name == "postgresql"
        if postgres {
            try await sql.raw("""
                CREATE FUNCTION reject_credential_target_update() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    RAISE EXCEPTION 'Unexpected credential target update';
                END;
                $$
                """)
                .run()
        }
        for table in ["groups", "inference_connections"] {
            let query: SQLQueryString = if postgres {
                """
                CREATE TRIGGER reject_credential_target_update BEFORE UPDATE ON \(ident: table)
                FOR EACH STATEMENT EXECUTE FUNCTION reject_credential_target_update()
                """
            } else {
                """
                CREATE TRIGGER \(ident: "reject_credential_target_update_" + table) BEFORE UPDATE ON \(ident: table)
                BEGIN SELECT RAISE(ABORT, 'Unexpected credential target update'); END
                """
            }
            try await sql.raw(query).run()
        }
    }

    static func enableDefault(
        _ route: InferenceConnectionService.Route, service: InferenceConnectionService, group: UUID, on sql: any SQLDatabase
    ) async throws -> InferenceConnectionService.DefaultGrant {
        let (_, access) = try await InferencePlatformDefaultEligibilityTests.platformAccess()
        let initial = try await InferencePlatformDefault.read(on: sql)
        let selected = try await service.setPlatformDefault(.init(
            expectedRevision: initial.revision, routeID: "registered", generation: route.generation, evidenceSHA256: route.evidenceSHA256
        ), access: access)
        let eligibility = try await service.setPlatformDefaultEligibility(.init(
            groupID: group, defaultRevision: selected.revision, expectedSequence: 0, eligible: true
        ), access: access)
        return .init(revision: selected.revision, sequence: eligibility.sequence)
    }

    static func credentialReplayAuthority(_ fixture: Fixture, canManage: @escaping @Sendable () -> Bool) -> AuthorizationService {
        AuthorizationService(grantorAuthority: .init { actor in
            if canManage() {
                return fixture.fetch(actor)
            }
            return .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: [])
        })
    }

    @Test
    func platformOnlyRouteRefusesTeamWritesWithoutUpdatingTargets() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-team-credential".utf8)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let base = try await Self.service(fixture, database: app.db)
            let route = InferenceConnectionService.Route(
                generation: 1,
                revision: "approved-revision",
                evidenceSHA256: String(repeating: "a", count: 64),
                platformTeams: [group],
                platformCredentialVault: { _ in
                    Issue.record("Team credential commands must not open the platform vault")
                    throw InferenceConnectionService.Failure.unavailable
                }
            )
            let service = InferenceConnectionService(database: app.db, authorization: base.authorization, routes: [Data("registered".utf8): route])
            let sql = try #require(app.db as? any SQLDatabase)
            let grant = try await Self.enableDefault(route, service: service, group: group, on: sql)
            try await Self.rejectCredentialTargetUpdates(on: sql)
            try await AuthContext.$current.withValue(Self.actor()) {
                let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Assigned", defaultGrant: grant)
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: UUID(), authentication: authentication
                    )
                }
                #expect(try await Self.credentialRowCounts(on: sql) == [0, 0, 0])
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Assigned", defaultGrant: grant)
                let rotate = InferenceConnectionService.CredentialTarget.rotate(connectionID: connection)
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.writeCredential(
                        groupID: group, target: rotate, credential: credential, requestID: UUID(), authentication: authentication
                    )
                }
                #expect(try await Self.credentialRowCounts(on: sql) == [1, 0, 0])
            }
        }
    }

    @Test(arguments: [false, true])
    func allRouteConfigurationsReplayCompletedCommandsWithoutUpdatingTargets(rotate: Bool) async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-team-credential".utf8)
        let changed = Data("synthetic-other".utf8)
        let request = UUID()
        let canManage = Mutex(true)
        let authorization = Self.credentialReplayAuthority(fixture) { canManage.withLock { $0 } }
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let original = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let route = InferenceConnectionService.Route(
                generation: 1, revision: "approved-revision", evidenceSHA256: String(repeating: "a", count: 64), platformTeams: [group]
            )
            let platform = InferenceConnectionService(database: database, authorization: authorization, routes: [Data("registered".utf8): route])
            let removed = InferenceConnectionService(database: database, authorization: authorization, routes: [:])
            try await AuthContext.$current.withValue(Self.actor()) {
                let target: InferenceConnectionService.CredentialTarget = if rotate {
                    .rotate(connectionID: try await original.create(groupID: group, routeID: "registered", label: "Study authoring"))
                } else {
                    .create(routeID: "registered", label: "Study authoring")
                }
                func write(_ service: InferenceConnectionService, _ bytes: Data) async throws -> InferenceConnectionService.Metadata {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: bytes, requestID: request, authentication: authentication
                    )
                }
                let receipt = try await write(original, credential)
                try await Self.rejectCredentialTargetUpdates(on: sql)
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                for service in [original, platform, removed] {
                    #expect(try await encoder.encode(write(service, credential)) == encoder.encode(receipt))
                    await #expect(throws: InferenceCredentialCommandStore.Failure.keyReused) { try await write(service, changed) }
                }
                canManage.withLock { $0 = false }
                let denial = await #expect(throws: ServerError.self) { try await write(platform, credential) }
                #expect(denial?.status == ServerError.forbidden.status)
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 1, 1])
            #expect(fixture.starts == 1)
        }
    }

    @Test
    func revokedDefaultGrantCannotReplayCompletedCreateOrRotateAfterRegrant() async throws {
        typealias Target = InferenceConnectionService.CredentialTarget
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-default".utf8)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let grant = try await Self.enableDefault(#require(service.configuredRoute("registered")), service: service, group: group, on: sql)
            let (_, access) = try await InferencePlatformDefaultEligibilityTests.platformAccess()
            try await AuthContext.$current.withValue(Self.actor()) {
                func write(_ target: Target, _ request: UUID) async throws -> InferenceConnectionService.Metadata {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
                let create = Target.create(routeID: "registered", label: "Study authoring", defaultGrant: grant)
                let createRequest = UUID()
                let created = try await write(create, createRequest)
                let rotate = Target.rotate(connectionID: created.id)
                let rotateRequest = UUID()
                let rotated = try await write(rotate, rotateRequest)
                try await Self.rejectCredentialTargetUpdates(on: sql)
                #expect(try await write(create, createRequest).credentialRevision == created.credentialRevision)
                #expect(try await write(rotate, rotateRequest).credentialRevision == rotated.credentialRevision)
                var sequence = grant.sequence
                for eligible in [false, true] {
                    let eligibility = try await service.setPlatformDefaultEligibility(.init(
                        groupID: group, defaultRevision: grant.revision, expectedSequence: sequence, eligible: eligible
                    ), access: access)
                    #expect(eligibility.sequence == sequence + 1 && eligibility.eligible == eligible)
                    sequence = eligibility.sequence
                    await #expect(throws: InferenceConnectionService.Failure.unavailable) { try await write(create, createRequest) }
                    await #expect(throws: InferenceConnectionService.Failure.unavailable) { try await write(rotate, rotateRequest) }
                }
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 2, 2])
            #expect(fixture.starts == 2)
        }
    }

    @Test
    func credentialCommandsReplayTheOriginalMaskedReceipt() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let initial = Data("synthetic-initial".utf8)
        let replacement = Data("synthetic-rotation".utf8)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            try await AuthContext.$current.withValue(Self.actor()) {
                let createID = UUID()
                let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
                let attempt: @Sendable () async throws -> InferenceConnectionService.Metadata? = {
                    do {
                        return try await service.writeCredential(
                            groupID: group, target: target, credential: initial, requestID: createID, authentication: authentication
                        )
                    } catch InferenceCredentialWrites.Failure.unavailable {
                        // A concurrent caller can reach the write before the winning reservation has completed.
                        return nil
                    }
                }
                async let first = attempt()
                async let second = attempt()
                let receipts = try await [first, second].compactMap { $0 }
                let created = try #require(receipts.first)
                #expect(receipts.allSatisfy { $0.id == created.id && $0.credentialRevision == created.credentialRevision })
                let createReplay = try await service.writeCredential(
                    groupID: group, target: target, credential: initial, requestID: createID, authentication: authentication
                )
                #expect(createReplay.id == created.id && createReplay.credentialRevision == created.credentialRevision)
                await #expect(throws: InferenceCredentialCommandStore.Failure.keyReused) {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: replacement, requestID: createID, authentication: authentication
                    )
                }
                try await Self.rotateAndReplay(
                    group: group, connection: created.id, replacement: replacement, service: service, authentication: authentication
                )
            }
            #expect(fixture.starts == 2)
        }
    }

    @Test
    func unfinishedCredentialCommandCannotFollowTheRouteToAnotherVault() async throws {
        let originalVault = Fixture(revokeOnSecondSend: false)
        let replacementVault = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-pending".utf8)
        let request = UUID()
        let digest = String(repeating: "b", count: 64)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            _ = try await Self.service(originalVault, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let original = try Self.configuredService(originalVault, database: database, generation: 1, beforePrepare: {
                try await Self.advanceCredentialRoute(on: sql, digest: digest)
            })
            let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
            try await AuthContext.$current.withValue(Self.actor()) {
                // Transport preparation runs after the plan commits and before the reservation is authorized.
                await #expect(throws: InferenceConnectionService.Failure.policyChanged) {
                    try await original.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
                try await Self.expectUnfinishedCommand(on: sql)
                let versionsBeforeRetry = try await sql.raw("SELECT id FROM inference_credential_versions").all()
                try #require(versionsBeforeRetry.isEmpty)
                let restarted = try Self.configuredService(
                    replacementVault, database: database, generation: 2, evidence: digest, secretID: "replacement"
                )
                try await restarted.validateRouteRegistrations()
                await #expect(throws: InferenceCredentialCommandStore.Failure.keyReused) {
                    try await restarted.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
                try await Self.expectUnfinishedCommand(on: sql)
                let versions = try await sql.raw("SELECT id FROM inference_credential_versions").all()
                #expect(versions.isEmpty)
                #expect(originalVault.starts == 0)
                #expect(replacementVault.starts == 0)
            }
        }
    }

    @Test
    func credentialRouteDriftAfterReservationCannotStartTransport() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
        let digest = String(repeating: "b", count: 64)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            _ = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let preparations = Mutex<Int?>(nil)
            let advanceAtDispatch: @Sendable () async throws -> Void = {
                // Reservation prepares and refreshes under lock. Advance the route during the following dispatch preparation.
                let dispatch = preparations.withLock { count -> Bool in
                    guard let previous = count else {
                        return false
                    }
                    count = previous + 1
                    return previous == 2
                }
                if dispatch {
                    try await Self.advanceCredentialRoute(on: sql, digest: digest)
                }
            }
            let original = try Self.configuredService(
                fixture, database: database, generation: 1, beforeAuthority: advanceAtDispatch, beforePrepare: { preparations.withLock { $0 = 0 } }
            )
            await AuthContext.$current.withValue(Self.actor()) {
                await #expect(throws: (any Error).self) {
                    try await original.writeCredential(
                        groupID: group, target: target, credential: Data("synthetic-pending".utf8), requestID: UUID(), authentication: authentication
                    )
                }
            }
            let advanced = try await sql.raw("SELECT route_id FROM inference_route_registrations WHERE generation = 2").first()
            #expect(advanced != nil)
            let versions = try await sql.raw("SELECT state FROM inference_credential_versions").all()
            try #require(versions.count == 1)
            #expect(try versions[0].decode(column: "state", as: String.self) == "not-sent")
            try await Self.expectUnfinishedCommand(on: sql)
            #expect(fixture.starts == 0)
        }
    }

    @Test(arguments: [false, true])
    func completedCredentialCommandReplaysTheExactReceiptAfterRouteDrift(removeRoute: Bool) async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-initial".utf8)
        let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
        let request = UUID()
        let digest = String(repeating: "b", count: 64)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let receipt = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.writeCredential(
                    groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                )
            }
            try await Self.advanceCredentialRoute(on: sql, digest: digest)
            let restarted = if removeRoute {
                InferenceConnectionService(database: database, authorization: service.authorization, routes: [:])
            } else {
                try Self.configuredService(fixture, database: database, generation: 2, platformTeams: [UUID()], evidence: digest)
            }
            try await restarted.validateRouteRegistrations()
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 1, 1])
            #expect(fixture.starts == 1)
            try await AuthContext.$current.withValue(Self.actor()) {
                let replay = try await restarted.writeCredential(
                    groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                #expect(try encoder.encode(replay) == encoder.encode(receipt))
                await #expect(throws: InferenceCredentialCommandStore.Failure.keyReused) {
                    try await restarted.writeCredential(
                        groupID: group, target: target, credential: Data("synthetic-other".utf8), requestID: request, authentication: authentication
                    )
                }
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 1, 1])
            #expect(fixture.starts == 1)
        }
    }
}


extension InferenceConnectionServiceTests {
    private static func verifySignerRetry(
        service: InferenceConnectionService, group: UUID, connection: UUID, on sql: any SQLDatabase
    ) async throws {
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-team-credential".utf8)
        let request = UUID()
        func write() async throws -> InferenceConnectionService.Metadata {
            try await service.writeCredential(
                groupID: group, target: .rotate(connectionID: connection), credential: credential, requestID: request, authentication: authentication
            )
        }
        await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await write() }
        #expect(try await credentialRowCounts(on: sql) == [1, 1, 0])
        let saved = try await write()
        #expect(saved.credentialRevision != nil)
        #expect(try await write().credentialRevision == saved.credentialRevision)
        #expect(try await credentialRowCounts(on: sql) == [1, 1, 1])
    }

    private static func verifyLostRotation(
        service: InferenceConnectionService, group: UUID, connection: UUID
    ) async throws {
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let request = UUID()
        let replacement = Data("synthetic-team-replacement".utf8)
        let before = try await service.metadata(groupID: group, connectionID: connection)
        func rotate(_ bytes: Data) async throws -> InferenceConnectionService.Metadata {
            try await service.writeCredential(
                groupID: group, target: .rotate(connectionID: connection), credential: bytes, requestID: request, authentication: authentication
            )
        }
        await #expect(throws: ManagedInferenceCredentialStore.Failure.writeUnconfirmed) { try await rotate(replacement) }
        await #expect(throws: InferenceCredentialCommandStore.Failure.keyReused) { try await rotate(Data("other-fixture".utf8)) }
        #expect(try await service.metadata(groupID: group, connectionID: connection).credentialRevision == before.credentialRevision)
        let recovered = try await rotate(replacement)
        #expect(recovered.credentialRevision != before.credentialRevision && recovered.lastFour == "ment")
        #expect(try await rotate(replacement).credentialRevision == recovered.credentialRevision)
    }

    @Test
    func awsCommandsRecoverSignerFailureAndLostRotationReceipts() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let base = try await Self.service(fixture, database: app.db)
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await base.create(groupID: group, routeID: "registered", label: "AWS team")
                let fail = Mutex(true)
                try await AWSCredentialVaultTests.withTeamVault(reply: .lostPut, groupID: group, connectionID: connection, beforeSigning: {
                    let first = fail.withLock { value in
                        defer { value = false }
                        return value
                    }
                    if first { throw ManagedCredentialVault.Failure.unavailable }
                }) { vault, _, transport in
                    let route = InferenceConnectionService.Route(
                        generation: 1,
                        revision: "approved-revision",
                        evidenceSHA256: String(repeating: "a", count: 64),
                        credentialStore: { _, _ in ManagedInferenceCredentialStore(aws: vault) }
                    )
                    let service = InferenceConnectionService(
                        database: app.db, authorization: base.authorization, routes: [Data("registered".utf8): route]
                    )
                    let sql = try #require(app.db as? any SQLDatabase)
                    try await Self.verifySignerRetry(service: service, group: group, connection: connection, on: sql)
                    #expect(transport.state.withLock { $0.operations } == ["secretsmanager.CreateSecret"])
                    try await Self.verifyLostRotation(service: service, group: group, connection: connection)
                    #expect(transport.state.withLock { $0.operations } == [
                        "secretsmanager.CreateSecret", "secretsmanager.PutSecretValue", "secretsmanager.GetSecretValue"
                    ])
                }
            }
        }
    }
}
