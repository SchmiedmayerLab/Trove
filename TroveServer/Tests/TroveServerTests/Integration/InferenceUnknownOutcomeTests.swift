// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


/// The charge and the check block of requests whose outcome is unknown.
struct InferenceUnknownOutcomeTests {
    /// Times in seconds from the start of the charged day.
    struct Charge: Sendable {
        let reserved: Int
        var settled: Int?
        var outcome: String?
        var input: Int?
        var output: Int?
        let expected: Int
    }

    struct Block: Sendable {
        let reserved: Int
        var settled: Int?
        var result: String?
        var input: Int?
        var output: Int?
        let blocks: Bool
    }

    private static let day = 1_700_006_400

    private static func attempt(_ charge: Charge) -> LedgerFixtures.Attempt {
        .init(
            reservedAt: day + charge.reserved,
            settledAt: charge.settled.map { day + $0 },
            outcome: charge.outcome,
            input: charge.input,
            output: charge.output
        )
    }

    @Test(arguments: [
        Charge(reserved: 0, expected: 1000),
        Charge(reserved: -3600, expected: 1000),
        Charge(reserved: -3601, expected: 0),
        Charge(reserved: -86_400, expected: 0),
        // The settlement time of an uncertain attempt does not matter.
        Charge(reserved: -3600, settled: 5, outcome: "uncertain", expected: 1000),
        Charge(reserved: -3601, settled: 5, outcome: "uncertain", expected: 0),
        Charge(reserved: -3600, settled: -5, outcome: "uncertain", input: 1500, expected: 1500),
        Charge(reserved: -3601, settled: 5, outcome: "uncertain", input: 1500, expected: 0),
        Charge(reserved: -10, settled: -5, outcome: "uncertain", input: 1500, expected: 1500),
        Charge(reserved: -10, settled: -5, outcome: "uncertain", output: 150, expected: 1000),
        Charge(reserved: -10, settled: -1, outcome: "measured", input: 40, output: 3, expected: 0),
        Charge(reserved: -10, settled: 5, outcome: "measured", input: 40, output: 3, expected: 40),
        Charge(reserved: 0, settled: 5, outcome: "not_sent", input: 0, output: 0, expected: 0)
    ])
    func chargesAnAuthoringRequest(charge: Charge) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let attempt = Self.attempt(charge)
            try await LedgerFixtures.insertHosted(attempt, on: app.db)
            #expect(try await LedgerFixtures.chargedInput(attempt.allowance, day: Self.day, on: app.db) == charge.expected)
        }
    }

    @Test(arguments: [
        Charge(reserved: 0, expected: 128),
        Charge(reserved: -3600, expected: 128),
        Charge(reserved: -3601, expected: 0),
        Charge(reserved: -3600, settled: 5, outcome: "uncertain", expected: 128),
        Charge(reserved: -3601, settled: 5, outcome: "uncertain", expected: 0),
        Charge(reserved: -3600, settled: -5, outcome: "uncertain", input: 160, expected: 160),
        Charge(reserved: -3601, settled: 5, outcome: "uncertain", input: 160, expected: 0),
        Charge(reserved: -10, settled: -5, outcome: "uncertain", input: 160, expected: 160),
        Charge(reserved: -10, settled: -1, outcome: "passed", input: 40, output: 3, expected: 0),
        Charge(reserved: -10, settled: 5, outcome: "passed", input: 40, output: 3, expected: 128),
        Charge(reserved: 0, settled: 5, outcome: "not_sent", input: 0, output: 0, expected: 0)
    ])
    func chargesAConnectionCheck(charge: Charge) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let attempt = Self.attempt(charge)
            try await LedgerFixtures.insertCheck(attempt, on: app.db)
            #expect(try await LedgerFixtures.chargedInput(attempt.allowance, day: Self.day, on: app.db) == charge.expected)
        }
    }

    /// Times in seconds from the instant of the next check.
    @Test(arguments: [
        Block(reserved: -600, blocks: true),
        Block(reserved: -601, blocks: false),
        Block(reserved: -600, settled: -300, result: "uncertain", blocks: true),
        Block(reserved: -601, settled: 0, result: "uncertain", blocks: false),
        Block(reserved: -600, settled: -300, result: "uncertain", input: 160, blocks: true),
        Block(reserved: -601, settled: 0, result: "uncertain", input: 160, blocks: false),
        Block(reserved: -70, settled: -60, result: "passed", input: 12, output: 1, blocks: true),
        Block(reserved: -70, settled: -61, result: "passed", input: 12, output: 1, blocks: false)
    ])
    func blocksFurtherChecks(block: Block) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let attempt = LedgerFixtures.Attempt(
                reservedAt: Self.day + block.reserved,
                settledAt: block.settled.map { Self.day + $0 },
                outcome: block.result,
                input: block.input,
                output: block.output
            )
            try await LedgerFixtures.insertCheck(attempt, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let fence = InferenceConnectionCheckSchema.allowanceFence(allowanceID: "\(bind: attempt.allowance)", now: "\(literal: Self.day)")
            let row = try #require(try await sql.raw("SELECT \(fence) AS blocked").first())
            #expect(try row.decode(column: "blocked", as: Bool.self) == block.blocks)
        }
    }

    @Test
    func aLateMeasurementIsChargedOnItsSettlementDay() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let attempt = LedgerFixtures.Attempt(reservedAt: Int(Date().timeIntervalSince1970) - 2 * 86_400)
            try await LedgerFixtures.insertHosted(attempt, on: app.db)
            try await HostedAuthoringUsage.settle(
                .init(auditID: attempt.id, proof: attempt.proof), as: .measured(.init(input: 40, output: 3)), on: app.db
            )
            let row = try #require(try await sql.raw("SELECT settled_at FROM hosted_authoring_attempts WHERE audit_id = \(bind: attempt.id)").first())
            let settled = try Int(row.decode(column: "settled_at", as: Int64.self))
            let today = settled - settled % 86_400
            #expect(try await LedgerFixtures.chargedInput(attempt.allowance, day: today, on: app.db) == 40)
            #expect(try await LedgerFixtures.chargedInput(attempt.allowance, day: today + 86_400, on: app.db) == 0)
        }
    }
}


extension InferenceConnectionCheckDispatchTests {
    @Test(arguments: [(30, true), (60, false)])
    func aCheckIsSentOnlyWithinItsDispatchWindow(age: Int, isSent: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let service = try await Self.service(database: database, store: Store(), group: group, complete: true, beforeRead: {
                try await LedgerFixtures.backdate("inference_connection_check_attempts", by: age, on: database)
            })
            try await AuthContext.$current.withValue(Self.actor()) {
                let id = try await service.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await service.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                #expect(try await service.check(groupID: group, connectionID: id) == (isSent ? .passed : .failed))
            }
            let sql = try #require(database as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT result FROM inference_connection_check_attempts").first())
            #expect(try row.decode(column: "result", as: String.self) == (isSent ? "passed" : "not_sent"))
        }
    }

    @Test
    func anUnknownCheckStopsBlockingAfterTenMinutes() async throws {
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, name: "CheckA").requireId()
            let store = Store()
            let service = try await Self.service(database: database, store: store, group: group, complete: false)
            try await AuthContext.$current.withValue(Self.actor()) {
                let id = try await service.create(groupID: group, routeID: "registered", label: "Check")
                _ = try await service.rotate(groupID: group, connectionID: id, credential: Data("active-check-fixture".utf8))
                #expect(try await service.check(groupID: group, connectionID: id) == .failed)
                await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                    try await service.check(groupID: group, connectionID: id)
                }
                try await LedgerFixtures.backdate(
                    "inference_connection_check_attempts", by: InferenceConnectionCheckSchema.unknownOutcomeBlockSeconds + 1, on: database
                )
                #expect(try await service.check(groupID: group, connectionID: id) == .failed)
            }
            #expect(await store.reads.count == 2)
        }
    }
}


extension HostedAuthoringFlowTests {
    @Test(arguments: [(60, true), (120, false)])
    func anAuthoringRequestIsSentOnlyWithinItsDispatchWindow(age: Int, isSent: Bool) async throws {
        let document = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.pdf"))
        let proposal = try String(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.json"), encoding: .utf8)
        let fixture = Fixture(document: .init(bytes: document, format: .pdf), proposal: proposal)
        let extractor = AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) }
        let ownerGroupID = UUID()
        try await HostedAuthoringLoopback.withProvider(configure: { Self.configureProvider($0, fixture: fixture) }) { _, providerURL, policy in
            let route = Self.route(endpoint: providerURL, ownerGroupID: ownerGroupID)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority,
                authoringExtractor: extractor,
                inferenceConnections: { app in
                    try await Self.hostedRuntime(fixture.vault, app: app, route: route, policy: policy) {
                        try await LedgerFixtures.backdate("hosted_authoring_attempts", by: age, on: app.db)
                    }
                }
            ) { app, token in
                let target = try await Self.hostedTarget(fixture, route: route, app: app, token: token)
                let response = try await target.hostedRequest().send(on: app, token: token)
                #expect(response.status == (isSent ? .ok : .serviceUnavailable))
                #expect(await fixture.vault.sends == (isSent ? 1 : 0))
                let sql = try #require(app.db as? any SQLDatabase)
                let row = try #require(try await sql.raw("SELECT outcome FROM hosted_authoring_attempts").first())
                #expect(try row.decode(column: "outcome", as: String.self) == (isSent ? "measured" : "not_sent"))
            }
        }
    }
}
