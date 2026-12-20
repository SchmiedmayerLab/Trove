// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension RecoveryGateTests {
    private struct InferenceScopeFixture {
        let route = UUID()
        let otherRoute = UUID()
        let first = UUID()
        let second = UUID()
        let withoutRegistration = UUID()

        func insert(teams: Fixture, on sql: any SQLDatabase) async throws {
            for (id, name) in [(route, "fixture-route"), (otherRoute, "other-route")] {
                try await sql.raw("""
                    INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                    VALUES (\(bind: id), \(bind: name), 1, 'fixture', \(bind: String(repeating: "0", count: 64)), 'fixture-allowance')
                    """)
                    .run()
            }
            for (id, team, routeName) in [
                (first, teams.team, "fixture-route"),
                (second, teams.other, "fixture-route"),
                (withoutRegistration, teams.team, "unregistered-route")
            ] {
                try await sql.raw("""
                    INSERT INTO inference_connections (id, group_id, label, route_id)
                    VALUES (\(bind: id), \(bind: team), 'fixture-connection', \(bind: routeName))
                    """)
                    .run()
            }
        }
    }

    @Test
    func inferenceConnectionScopesIncludeExactRouteAndTeamAncestors() throws {
        let route = UUID()
        let team = UUID()
        let connection = UUID()
        let first = RecoveryScopeID.inferenceConnection(team: team, route: route, connection: connection)
        let second = RecoveryScopeID.inferenceConnection(team: UUID(), route: route, connection: UUID())
        let scopes = try RecoveryGateScopes(write: [first, second])
        #expect(scopes.read == first.ancestors.union(second.ancestors))
        #expect(first.ancestors == [.team(team), .inferenceRoute(route)])
        #expect(first.ancestors.intersection(second.ancestors) == [.inferenceRoute(route)])
        #expect(try RecoveryGateScopes(json: scopes.json) == scopes)
        #expect(try RecoveryGateScopes(journal: scopes.journal) == scopes)

        let conflicting = RecoveryScopeID.inferenceConnection(team: team, route: UUID(), connection: connection)
        #expect(first.lockIdentity == conflicting.lockIdentity)
        #expect(throws: RecoveryGateError.invalid) { try RecoveryGateScopes(read: [first, conflicting]) }
    }

    @Test
    func inferenceScopeAdmissionRequiresNativeRouteAndTeamOwnership() async throws {
        try await TestApp.withApp { app, _ in
            let teams = Fixture()
            let gates = try await teams.install(on: app)
            let fixture = InferenceScopeFixture()
            try await fixture.insert(teams: teams, on: try #require(app.db as? any SQLDatabase))
            let valid = RecoveryScopeID.inferenceConnection(team: teams.team, route: fixture.route, connection: fixture.first)
            let wrongTeam = RecoveryScopeID.inferenceConnection(team: teams.other, route: fixture.route, connection: fixture.first)
            let wrongRoute = RecoveryScopeID.inferenceConnection(team: teams.team, route: fixture.otherRoute, connection: fixture.first)
            for scope in [wrongTeam, wrongRoute] {
                await #expect(throws: RecoveryGateError.invalid) {
                    try await gates.effect(RecoveryGateScopes(read: [scope])) { _ in
                        Issue.record("Conflicting inference connection identity must not admit an effect")
                    }
                }
            }
            try await gates.effect(RecoveryGateScopes(read: [valid])) { _ in }
            for scope in [
                RecoveryScopeID.inferenceRoute(UUID()),
                .inferenceConnection(team: teams.team, route: fixture.route, connection: UUID()),
                .inferenceConnection(team: teams.team, route: fixture.route, connection: fixture.withoutRegistration)
            ] {
                await #expect(throws: RecoveryGateError.missingTarget) {
                    try await gates.effect(RecoveryGateScopes(read: [scope])) { _ in
                        Issue.record("Missing inference route or connection must not admit an effect")
                    }
                }
            }
        }
    }

    @Test
    func pendingInferenceRouteExcludesConnectionsAcrossTeams() async throws {
        try await TestApp.withApp { app, _ in
            let teams = Fixture()
            let gates = try await teams.install(on: app)
            let fixture = InferenceScopeFixture()
            try await fixture.insert(teams: teams, on: try #require(app.db as? any SQLDatabase))
            let first = RecoveryScopeID.inferenceConnection(team: teams.team, route: fixture.route, connection: fixture.first)
            let second = RecoveryScopeID.inferenceConnection(team: teams.other, route: fixture.route, connection: fixture.second)
            try await gates.effect(RecoveryGateScopes(read: [first, second])) { _ in }
            // The synthetic SQL probe exercises pending intersection without credentials or dispatch.
            let restriction = try teams.probe(.inferenceRoute(fixture.route))
            try await restriction.register(on: gates)
            #expect(try await restriction.pendingCount(on: gates) == 1)
            for scope in [first, second] {
                await #expect(throws: RecoveryGateError.pending) {
                    try await gates.effect(RecoveryGateScopes(read: [scope])) { _ in
                        Issue.record("Pending route restriction must exclude dependent connections across teams")
                    }
                }
            }
            try await gates.effect(RecoveryGateScopes(read: [.inferenceRoute(fixture.otherRoute)])) { _ in }
        }
    }
}
