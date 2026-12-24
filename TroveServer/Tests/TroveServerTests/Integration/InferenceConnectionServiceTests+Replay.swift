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


extension InferenceConnectionServiceTests {
    @Test
    func replayingAnEarlierRotationKeepsTheNewerTeamVersion() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
                let target = InferenceConnectionService.CredentialTarget.rotate(connectionID: connection)
                func rotate(_ value: String, _ request: UUID) async throws -> UUID {
                    let receipt = try await service.writeCredential(
                        groupID: group, target: target, credential: Data(value.utf8), requestID: request, authentication: authentication
                    )
                    return try #require(receipt.credentialRevision)
                }
                let request = UUID()
                let first = try await rotate("synthetic-first", request)
                let second = try await rotate("synthetic-second", UUID())
                #expect(first != second)
                #expect(try await rotate("synthetic-first", request) == first)
                #expect(try await service.metadata(groupID: group, connectionID: connection).credentialRevision == second)
                #expect(fixture.starts == 2)
            }
        }
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL row locks"),
        arguments: [false, true], [false, true]
    )
    func authorityRevokedWhileReplayWaitsForALockCannotReceiveAReceipt(rotate: Bool, boundGrant: Bool) async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-original".utf8)
        let request = UUID()
        let canManage = Mutex(true)
        let authorization = Self.credentialReplayAuthority(fixture) { canManage.withLock { $0 } }
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let original = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let grant: InferenceConnectionService.DefaultGrant? = if boundGrant {
                try await Self.enableDefault(#require(original.configuredRoute("registered")), service: original, group: group, on: sql)
            } else {
                nil
            }
            try await AuthContext.$current.withValue(Self.actor()) {
                let target: InferenceConnectionService.CredentialTarget = if rotate {
                    .rotate(connectionID: try await original.create(
                        groupID: group, routeID: "registered", label: "Study authoring", defaultGrant: grant
                    ))
                } else {
                    .create(routeID: "registered", label: "Study authoring", defaultGrant: grant)
                }
                let receipt = try await original.writeCredential(
                    groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                )
                try await Self.rejectCredentialTargetUpdates(on: sql)
                let removed = InferenceConnectionService(database: database, authorization: authorization, routes: [:])
                let query = Self.replayLock(group: group, connection: rotate ? receipt.id : nil, boundGrant: boundGrant)
                try await Self.expectRevocationWhileWaiting(on: database, lock: query, revoke: { canManage.withLock { $0 = false } }) {
                    try await removed.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 1, 1])
            #expect(fixture.starts == 1)
        }
    }

    @Test(
        .enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL row locks"),
        arguments: [false, true], ["synthetic-original", "synthetic-changed"]
    )
    func authorityRevokedWhilePendingReplayWaitsForTheTargetLockIsForbidden(rotate: Bool, retryCredential: String) async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let credential = Data("synthetic-original".utf8)
        let request = UUID()
        let canManage = Mutex(true)
        let authorization = Self.credentialReplayAuthority(fixture) { canManage.withLock { $0 } }
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let registered = try await Self.service(fixture, database: database)
            let sql = try #require(database as? any SQLDatabase)
            let original = try Self.configuredService(fixture, database: database, generation: 1, beforePrepare: {
                throw ManagedCredentialVault.Failure.unavailable
            })
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection: UUID? = if rotate {
                    try await registered.create(groupID: group, routeID: "registered", label: "Study authoring")
                } else {
                    nil
                }
                let target = connection.map { InferenceConnectionService.CredentialTarget.rotate(connectionID: $0) }
                    ?? .create(routeID: "registered", label: "Study authoring")
                try await #require(throws: ManagedInferenceCredentialStore.Failure.unavailable) {
                    try await original.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
                let auditCount = try await sql.raw("SELECT id FROM audit_events").all().count
                try await Self.rejectCredentialTargetUpdates(on: sql)
                let removed = InferenceConnectionService(database: database, authorization: authorization, routes: [:])
                let query = Self.replayLock(group: group, connection: connection, boundGrant: false)
                try await Self.expectRevocationWhileWaiting(on: database, lock: query, revoke: { canManage.withLock { $0 = false } }) {
                    try await removed.writeCredential(
                        groupID: group, target: target, credential: Data(retryCredential.utf8), requestID: request, authentication: authentication
                    )
                }
                #expect(try await sql.raw("SELECT id FROM audit_events").all().count == auditCount)
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 1, 0])
            let pending = try await sql.raw("SELECT id FROM inference_credential_commands WHERE receipt IS NULL").all()
            #expect(pending.count == 1)
            #expect(fixture.starts == 0)
        }
    }

    @Test(arguments: [false, true])
    func aBoundReceiptRequiresThePersistedActiveRouteWithAnEmptyRouteMap(retired: Bool) async throws {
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
            let removed = InferenceConnectionService(database: database, authorization: service.authorization, routes: [:])
            try await AuthContext.$current.withValue(Self.actor()) {
                func write(
                    _ writer: InferenceConnectionService, _ target: Target, _ request: UUID
                ) async throws -> InferenceConnectionService.Metadata {
                    try await writer.writeCredential(
                        groupID: group, target: target, credential: credential, requestID: request, authentication: authentication
                    )
                }
                let create = Target.create(routeID: "registered", label: "Study authoring", defaultGrant: grant)
                let createRequest = UUID()
                let created = try await write(service, create, createRequest)
                let rotate = Target.rotate(connectionID: created.id)
                let rotateRequest = UUID()
                let rotated = try await write(service, rotate, rotateRequest)
                try await Self.rejectCredentialTargetUpdates(on: sql)
                #expect(try await write(removed, create, createRequest).credentialRevision == created.credentialRevision)
                #expect(try await write(removed, rotate, rotateRequest).credentialRevision == rotated.credentialRevision)
                try await sql.raw("""
                    UPDATE inference_route_registrations SET generation = 2, retired = \(bind: retired) WHERE route_id = 'registered'
                    """)
                    .run()
                #expect(try await InferenceRouteRegistration.isActive("registered", generation: 2, on: sql) == !retired)
                let settings = try await InferencePlatformDefault.read(on: sql)
                try await settings.requireGrant(grant, routeID: "registered", generation: 1, groupID: group, on: sql)
                await #expect(throws: InferenceConnectionService.Failure.unavailable) { try await write(removed, create, createRequest) }
                await #expect(throws: InferenceConnectionService.Failure.unavailable) { try await write(removed, rotate, rotateRequest) }
            }
            #expect(try await Self.credentialRowCounts(on: sql) == [1, 2, 2])
            #expect(fixture.starts == 2)
        }
    }
}


extension InferenceConnectionServiceTests {
    private static func replayLock(group: UUID, connection: UUID?, boundGrant: Bool) -> SQLQueryString {
        if boundGrant {
            return "SELECT revision FROM inference_platform_default WHERE singleton = 1 FOR UPDATE"
        }
        if let connection {
            return "SELECT id FROM inference_connections WHERE id = \(bind: connection) FOR UPDATE"
        }
        return "SELECT id FROM groups WHERE id = \(bind: group) FOR UPDATE"
    }

    private static func expectRevocationWhileWaiting(
        on database: any Database,
        lock: SQLQueryString,
        revoke: @escaping @Sendable () -> Void,
        replay: @escaping @Sendable () async throws -> InferenceConnectionService.Metadata
    ) async throws {
        let actor = try AuthContext.requireCurrent()
        let competing = try await database.transaction { held in
            let locked = try #require(held as? any SQLDatabase)
            try await locked.raw(lock).run()
            let request = Task {
                try await AuthContext.$current.withValue(actor) { try await replay() }
            }
            do {
                try await Self.waitForCredentialLock(on: locked)
                revoke()
            } catch {
                request.cancel()
                throw error
            }
            return request
        }
        let denial = await #expect(throws: ServerError.self) { try await competing.value }
        #expect(denial?.status == ServerError.forbidden.status)
    }
}
