// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct InferenceConnectionCheckDispatchTests {
    private static func rejectIntentCommit(on sql: any SQLDatabase) async throws {
        try await sql.raw("CREATE TABLE check_fixture_parent (id INTEGER PRIMARY KEY)").run()
        try await sql.raw("""
            CREATE TABLE check_fixture_child (id INTEGER REFERENCES check_fixture_parent(id) DEFERRABLE INITIALLY DEFERRED)
            """)
            .run()
        if sql.dialect.name == "sqlite" {
            try await sql.raw("""
                CREATE TRIGGER reject_check_commit AFTER INSERT ON inference_connection_check_attempts
                BEGIN INSERT INTO check_fixture_child VALUES (1); END
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE FUNCTION reject_check_commit() RETURNS trigger AS $$
                BEGIN INSERT INTO check_fixture_child VALUES (1); RETURN NEW; END;
                $$ LANGUAGE plpgsql
                """)
                .run()
            try await sql.raw("""
                CREATE TRIGGER reject_check_commit AFTER INSERT ON inference_connection_check_attempts
                FOR EACH ROW EXECUTE FUNCTION reject_check_commit()
                """)
                .run()
        }
    }

    private static func requireCheckResult(_ result: String, revision: UUID, database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let attempt = try #require(try await sql.raw("SELECT credential_id, result FROM inference_connection_check_attempts").first())
        #expect(try attempt.decode(column: "credential_id", as: UUID.self) == revision)
        #expect(try attempt.decode(column: "result", as: String.self) == result)
    }

    @Test(arguments: [true, false])
    func checkCommitsExactIntentAndFencesOtherConnections(complete: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let otherGroup = try await GroupFixtures.createGroup(on: database, name: "CheckB").requireId()
            let store = Store()
            try await AuthContext.$current.withValue(Self.actor()) {
                let alias = try await Self.activeConnection(database: database, group: otherGroup, routeID: "alias")
                let separate = try await Self.activeConnection(
                    database: database, group: otherGroup, routeID: "separate", allowanceID: "separate-pool"
                )
                let service = try await Self.service(database: database, store: store, group: group, complete: complete, duringCheck: {
                    // The first intent is committed and still unsettled throughout these calls.
                    await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                        try await alias.check()
                    }
                    let separateOutcome = try? await separate.check()
                    #expect(separateOutcome == .passed)
                })
                let first = try await service.create(groupID: group, routeID: "registered", label: "First")
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.check(groupID: group, connectionID: first)
                }
                _ = try await service.rotate(groupID: group, connectionID: first, credential: Data("superseded-fixture".utf8))
                let revision = try await service.rotate(
                    groupID: group, connectionID: first, credential: Data("active-check-fixture".utf8)
                )

                #expect(try await service.check(groupID: group, connectionID: first) == (complete ? .passed : .failed))
                await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                    try await alias.check()
                }
                let sql = try #require(database as? any SQLDatabase)
                try await Self.verifyExactResults(complete: complete, revision: revision, on: sql)
                #expect(await store.reads == ["projects/1/secrets/check-fixture/versions/2"])
                #expect(await alias.store.reads.isEmpty)
                #expect(await separate.store.reads.count == 1)
                try await Self.verifyEvidenceIsImmutable(on: sql)
            }
        }
    }

    @Test(arguments: [false, true])
    func checkDispatchRequiresTheCommittedSelectionEpoch(changeSelection: Bool) async throws {
        let store = Store()
        let readHook = Mutex<(@Sendable () async throws -> Void)?>(nil)
        let sends = Mutex(0)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let service = try await Self.service(
                database: database,
                store: store,
                group: group,
                complete: true,
                platformCredentialVault: { _ in throw InferenceConnectionService.Failure.unavailable },
                beforeRead: { try await (readHook.withLock { $0 })?() },
                duringCheck: { sends.withLock { $0 += 1 } }
            )
            let shared = try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: "registered", digest: String(repeating: "a", count: 64), group: group, database: database
            )
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Selection fence")
                let revision = try await service.rotate(groupID: group, connectionID: connection, credential: Data("active-check-fixture".utf8))
                let changedEpoch = Mutex<UUID?>(nil)
                if changeSelection {
                    readHook.withLock { hook in
                        hook = {
                            let restored = try await InferenceConnectionSelectionTests.roundTrip(
                                service, group: group, connection: connection, shared: shared
                            )
                            changedEpoch.withLock { $0 = restored }
                        }
                    }
                }
                defer { readHook.withLock { $0 = nil } }

                #expect(try await service.check(groupID: group, connectionID: connection) == (changeSelection ? .failed : .passed))
                #expect(await store.reads.count == (changeSelection ? 0 : 1))
                #expect(sends.withLock { $0 } == (changeSelection ? 0 : 1))
                #expect((changedEpoch.withLock { $0 } != nil) == changeSelection)
                try await Self.requireCheckResult(changeSelection ? "not_sent" : "passed", revision: revision, database: database)
            }
        }
    }

    @Test
    func failedIntentCommitDoesNotAccessTheCredentialOrDispatch() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "CheckA").requireId()
            let store = Store()
            let service = try await Self.service(database: app.db, store: store, group: group, complete: true)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.rejectIntentCommit(on: sql)
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await service.rotate(
                    groupID: group, connectionID: connection, credential: Data("active-check-fixture".utf8)
                )
                await #expect(throws: (any Error).self) {
                    try await service.check(groupID: group, connectionID: connection)
                }
                #expect(await store.reads.isEmpty)
                let attempts = try await sql.raw("SELECT audit_id FROM inference_connection_check_attempts").all()
                let audits = try await sql.raw("SELECT id FROM audit_events WHERE action = 'inference.connection.check.intent'").all()
                #expect(attempts.isEmpty)
                #expect(audits.isEmpty)
            }
        }
    }
}


extension InferenceConnectionCheckDispatchTests {
    private struct ActiveCheckConnection: Sendable {
        let service: InferenceConnectionService
        let store: Store
        let group: UUID
        let id: UUID

        func check() async throws -> InferenceConnectionCheck.Outcome {
            try await service.check(groupID: group, connectionID: id)
        }
    }

    private struct CheckHistory: Decodable, Equatable {
        enum CodingKeys: String, CodingKey {
            case auditID = "audit_id"
            case credentialID = "credential_id"
            case routeID = "route_id"
            case routeGeneration = "route_generation"
            case routeRevision = "route_revision"
            case evidenceSHA256 = "evidence_sha256"
            case allowanceID = "upstream_allowance_id"
            case reservedAt = "reserved_at"
            case reservedInput = "reserved_input"
            case reservedOutput = "reserved_output"
            case settledAt = "settled_at"
            case result
        }

        let auditID: UUID
        let credentialID: UUID
        let routeID: String
        let routeGeneration: Int64
        let routeRevision: String
        let evidenceSHA256: String
        let allowanceID: String
        let reservedAt: Int64
        let reservedInput: Int64
        let reservedOutput: Int64
        let settledAt: Int64?
        let result: String?
    }

    private static func activeConnection(
        database: any Database, group: UUID, routeID: String, allowanceID: String = "check-pool"
    ) async throws -> ActiveCheckConnection {
        let store = Store(secretID: "check-\(routeID)")
        let service = try await Self.service(
            database: database, store: store, group: group, complete: true, routeID: routeID, allowanceID: allowanceID
        )
        let id = try await service.create(groupID: group, routeID: routeID, label: routeID)
        _ = try await service.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
        return ActiveCheckConnection(service: service, store: store, group: group, id: id)
    }

    private static func verifyExactResults(complete: Bool, revision: UUID, on sql: any SQLDatabase) async throws {
        let rows = try await sql.raw("""
            SELECT route_id, credential_id, result FROM inference_connection_check_attempts
            """)
            .all()
        let routeIDs = try rows.map { try $0.decode(column: "route_id", as: String.self) }
        #expect(routeIDs.sorted() == ["registered", "separate"])
        let row = try #require(routeIDs.firstIndex(of: "registered").map { rows[$0] })
        #expect(try row.decode(column: "credential_id", as: UUID.self) == revision)
        #expect(try row.decode(column: "result", as: String?.self) == (complete ? "passed" : nil))
    }

    private static func verifyEvidenceIsImmutable(on sql: any SQLDatabase) async throws {
        let select: SQLQueryString = """
            SELECT audit_id, credential_id, route_id, route_generation, route_revision, evidence_sha256, upstream_allowance_id,
                reserved_at, reserved_input, reserved_output, settled_at, result
            FROM inference_connection_check_attempts ORDER BY audit_id
            """
        let baseline = try await sql.raw(select).all(decoding: CheckHistory.self)
        try #require(!baseline.isEmpty)
        #expect(baseline.allSatisfy { $0.reservedInput == 128 && $0.reservedOutput == 8 })
        let insert = sql.dialect.name == "sqlite" ? "INSERT OR REPLACE" : "INSERT"
        let changes: [SQLQueryString] = [
            "UPDATE inference_connection_check_attempts SET route_revision = 'other'",
            "UPDATE inference_connection_check_attempts SET upstream_allowance_id = 'other-pool'",
            "DELETE FROM inference_connection_check_attempts",
            """
            \(unsafeRaw: insert) INTO inference_connection_check_attempts (
                audit_id, credential_id, route_id, route_generation, route_revision, evidence_sha256, upstream_allowance_id,
                reserved_at, reserved_input, reserved_output, settled_at, result
            ) \(select)
            """
        ]
        for change in changes {
            await #expect(throws: (any Error).self) {
                try await sql.raw(change).run()
            }
            #expect(try await sql.raw(select).all(decoding: CheckHistory.self) == baseline)
        }
    }

    static func waitForAllowanceContention(on sql: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let blocked = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND NOT granted
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if blocked != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the check to wait on the allowance lock")
    }

    static func verifyHostedChargeOnAnotherRoute(database: any Database) async throws {
        let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
        let alias = try await self.service(
            database: database, store: Store(), group: group, complete: true, routeID: "check-alias", allowanceID: "fixture"
        )
        try await AuthContext.$current.withValue(Self.actor()) {
            let id = try await alias.create(groupID: group, routeID: "check-alias", label: "Alias")
            _ = try await alias.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
            await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                try await alias.check(groupID: group, connectionID: id)
            }
        }
    }

    private static func verifyCancelledCheckSettlement(revision: UUID, on sql: any SQLDatabase) async throws {
        let rows = try await sql
            .raw("""
                SELECT credential_id, settled_at, result, measured_input, measured_output FROM inference_connection_check_attempts
                """)
            .all()
        try #require(rows.count == 1)
        let row = rows[0]
        #expect(try row.decode(column: "credential_id", as: UUID.self) == revision)
        #expect(try row.decode(column: "settled_at", as: Int64?.self) != nil)
        #expect(try row.decode(column: "result", as: String.self) == "uncertain")
        #expect(try row.decode(column: "measured_input", as: Int64.self) == 160)
        #expect(try row.decode(column: "measured_output", as: Int64?.self) == nil)
        // With only the original 128-token reservation this request would fit.
        let available = InferenceLedgerSchema.hasCapacity(allowance: "'check-pool'", day: "0", input: "9841", output: "0")
        let capacity = try #require(try await sql.raw("SELECT \(available) AS fits").first())
        #expect(try capacity.decode(column: "fits", as: Bool.self) == false)
    }

    @Test(arguments: [true, false])
    func recordsConfirmedOverrunEvenWhenCheckFails(allCounts: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "CheckA").requireId()
            let service = try await Self.service(
                database: app.db, store: Store(), group: group, complete: true, inputTokens: 160, outputTokens: allCounts ? 1 : nil
            )
            try await AuthContext.$current.withValue(Self.actor()) {
                let id = try await service.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await service.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                #expect(try await service.check(groupID: group, connectionID: id) == .failed)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql
                .raw("""
                    SELECT reserved_at, measured_input, measured_output FROM inference_connection_check_attempts WHERE result = \(bind: allCounts ? "failed" : "uncertain")
                    """)
                .first())
            #expect(try row.decode(column: "measured_input", as: Int64.self) == 160)
            #expect(try row.decode(column: "measured_output", as: Int64?.self) == (allCounts ? 1 : nil))
            // A day that starts within the hour keeps the observed lower bound of the uncertain check. The measured check ages out.
            let reservedAt = try Int(row.decode(column: "reserved_at", as: Int64.self))
            for (delay, input, fits) in [(3600, 9840, true), (3600, 9841, allCounts), (3601, 10_000, true)] {
                let available = InferenceLedgerSchema.hasCapacity(
                    allowance: "'check-pool'", day: "\(literal: reservedAt + delay)", input: "\(literal: input)", output: "1"
                )
                let capacity = try #require(try await sql.raw("SELECT \(available) AS fits").first())
                #expect(try capacity.decode(column: "fits", as: Bool.self) == fits)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledCheckSettlesTheObservedOverrun() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let barrier = InferenceCheckCancellationBarrier()
            let service = try await Self.service(
                database: database, store: Store(), group: group, complete: false, inputTokens: 160, outputTokens: nil, afterUsage: barrier
            )
            let sql = try #require(database as? any SQLDatabase)
            let revision = try await AuthContext.$current.withValue(Self.actor()) {
                let id = try await service.create(groupID: group, routeID: "registered", label: "Check")
                let revision = try await service.rotate(
                    groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8)
                )
                try await barrier.cancelCheck {
                    try await service.check(groupID: group, connectionID: id)
                } inspect: {
                    let pending = try await sql
                        .raw("""
                            SELECT audit_id FROM inference_connection_check_attempts
                            WHERE credential_id = \(bind: revision) AND settled_at IS NULL
                            """)
                        .first()
                    try #require(pending != nil)
                }
                return revision
            }
            try await Self.verifyCancelledCheckSettlement(revision: revision, on: sql)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL advisory locks"))
    func tokenExpiryWhileWaitingForTheAllowanceLockRefusesDispatch() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let store = Store()
            let routeID = UUID().uuidString
            let service = try await Self.service(database: database, store: store, group: group, complete: true, routeID: routeID)
            let connection = try await AuthContext.$current.withValue(Self.actor()) {
                let id = try await service.create(groupID: group, routeID: routeID, label: "Check")
                _ = try await service.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                return id
            }
            let competing = try await database.transaction { held in
                let sql = try #require(held as? any SQLDatabase)
                try await InferenceConnectionCheckSchema.lockAllowance("check-pool", on: sql)
                let actor = Self.actor(expiresAt: Date().addingTimeInterval(3))
                let request = Task {
                    try await AuthContext.$current.withValue(actor) {
                        try await service.check(groupID: group, connectionID: connection)
                    }
                }
                do {
                    try await Self.waitForAllowanceContention(on: sql)
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    request.cancel()
                    throw error
                }
                return request
            }
            await #expect {
                try await competing.value
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            #expect(await store.reads.isEmpty)
            let sql = try #require(database as? any SQLDatabase)
            let attempts = try await sql.raw("SELECT audit_id FROM inference_connection_check_attempts").all()
            #expect(attempts.isEmpty)
        }
    }
}


extension InferenceConnectionCheckDispatchTests {
    private static func requireCredentialEnvelopeRefusals(app: Application, token: String?, collection: String) async throws {
        let oversized = try await app.sendRequest(.POST, collection, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            try request.encodeJSONBody(["credential": String(repeating: "X", count: 32 * 1024)])
        })
        #expect(oversized.status.code == 413)

        let sentinel = "private-inference-header-fixture"
        let invalid = try await app.sendRequest(.POST, collection, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: sentinel)
            try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                routeId: "registered", label: "Check", credential: "fixture", requestedPurpose: .questionnaireAuthoring
            ))
        })
        #expect(invalid.status == .badRequest)
        #expect(!String(decoding: invalid.body.readableBytesView, as: UTF8.self).contains(sentinel))
    }

    @Test
    func httpCheckReturnsOnlyTheOutcomeAndThrottle() async throws {
        let groupID = UUID()
        let store = Store()
        try await TestApp.withApp(
            token: .researcher(groups: ["/CheckA/admin"]),
            inferenceConnections: { app in
                try await GroupFixtures.createGroup(on: app.db, id: groupID, name: "CheckA")
                let service = try await Self.service(
                    database: app.db, store: store, group: groupID, complete: true, actorSubject: "researcher-test-user"
                )
                let authentication = try CredentialEncryption(currentKeyID: "proof", keys: ["proof": SymmetricKey(size: .bits256)])
                return .init(service: service, authentication: authentication)
            }
        ) { app, token in
            let collection = "\(apiBasePath)/groups/\(groupID)/inference-connections"
            try await Self.requireCredentialEnvelopeRefusals(app: app, token: token, collection: collection)
            let requestID = UUID().uuidString
            let created = try await app.sendRequest(.POST, collection, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "Idempotency-Key", value: requestID)
                try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                    routeId: "registered", label: "Check", credential: "active-check-fixture", requestedPurpose: .questionnaireAuthoring
                ))
            })
            try #require(created.status == .created)
            #expect(created.headers.first(name: "Cache-Control") == "no-store")
            #expect(!String(decoding: created.body.readableBytesView, as: UTF8.self).contains("active-check-fixture"))
            let receipt = try JSONDecoder().decode(Components.Schemas.InferenceCredentialWriteReceipt.self, from: Data(buffer: created.body))
            #expect(receipt.value1.routeGeneration == "1")
            let check = "\(collection)/\(receipt.value1.connectionId)/check"
            let unexpectedBody = try await app.sendRequest(.POST, check, beforeRequest: { request in
                request.bearerAuth(token)
                try request.encodeJSONBody(["unexpected": "fixture"])
            })
            #expect(unexpectedBody.status.code == 413)
            #expect(await store.reads.isEmpty)
            let passed = try await app.sendRequest(.POST, check, beforeRequest: { $0.bearerAuth(token) })
            try #require(passed.status == .ok)
            #expect(passed.headers.first(name: "Cache-Control") == "no-store")
            let result = try JSONSerialization.jsonObject(with: Data(buffer: passed.body)) as? [String: String]
            #expect(result == ["outcome": "passed"])
            let limited = try await app.sendRequest(.POST, check, beforeRequest: { $0.bearerAuth(token) })
            #expect(limited.status == .tooManyRequests)
            #expect(await store.reads.count == 1)
        }
    }
}
