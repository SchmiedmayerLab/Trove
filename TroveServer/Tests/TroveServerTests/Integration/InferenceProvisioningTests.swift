// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


/// The database operator registers the deployment's routes and imports its provider key into the platform credential
/// vault once, through the platform administrator's calls, and never undoes an administrator's later change.
struct InferenceProvisioningTests {
    final class Provider: Sendable {
        let reads = Mutex(0)
        let writes = Mutex(0)
        /// The next provider writes that fail after the request was handed over.
        let failingWrites = Mutex(0)
        /// Errors with which the secret store refuses the next writes.
        let refusals = Mutex<[String]>([])
        let bodies = Mutex<[Data]>([])
        /// The versions that the vault read, by number.
        let vaultReads = Mutex<[Int]>([])
        /// Runs once when the next vault read is answered, after the read was handed over.
        let beforeNextReadAnswer = Mutex<(@Sendable () async throws -> Void)?>(nil)
    }

    static let key = "synthetic-gateway-key"
    static let provisioningEnvironment = Environment(name: "testing", arguments: ["TroveServer", ProvisionInferenceCommand.name])
    static let lab = InitialTeams.id(name: "Lab")
    static let sleep = InitialTeams.id(name: "Sleep")
    static let absent = InitialTeams.id(name: "Absent")

    static func routeJSON(teams: [UUID], generation: Int64 = 1, model: String = "gateway-model") -> String {
        let teamList = teams.map { "\"\($0.uuidString.lowercased())\"" }.joined(separator: ",")
        return """
            {"id":"gateway","generation":\(generation),"revision":"site-\(generation)","endpoint":"https://gateway.example/v1",
             "model":"\(model)","upstreamAllowanceID":"gateway-allowance","dataHandlingPolicy":"Deployment gateway",
             "storeResponses":false,"platformTeamIDs":[\(teamList)],"platformSecretProjectNumber":1,
             "platformSecretID":"synthetic-platform","inputBytes":8192,"outputBytes":4096,"inputTokens":2048,
             "outputTokens":1024,"wireBytes":16384,"timeoutSeconds":15}
            """
    }

    static func configuration(_ route: String) throws -> InferenceServingConfiguration {
        let keyring = #"{"version":1,"currentKeyID":"k","keys":[{"id":"k","keyBase64":"\#(Data(repeating: 7, count: 32).base64EncodedString())"}]}"#
        return try .init(routeBytes: Data(#"{"version":1,"routes":[\#(route)]}"#.utf8), keyBytes: Data(keyring.utf8))
    }

    private static func read(_ url: URL, secret: String, provider: Provider) throws -> ManagedInferenceCredentialStore.PreparedRequest {
        let path = url.absoluteString.replacingOccurrences(of: "https://secretmanager.googleapis.com/v1/\(secret)/versions/", with: "")
        let version = try #require(Int(path.replacingOccurrences(of: ":access", with: "")))
        provider.vaultReads.withLock { $0.append(version) }
        let stored = try #require(provider.bodies.withLock { $0.indices.contains(version - 1) ? $0[version - 1] : nil })
        let object = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        let reply = try JSONSerialization.data(withJSONObject: ["name": "\(secret)/versions/\(version)", "payload": object["payload"] ?? [:]])
        return .read {
            .init(response: {
                let hook = provider.beforeNextReadAnswer.withLock { hook in
                    defer { hook = nil }
                    return hook
                }
                try await hook?()
                return reply
            }, cancel: {})
        }
    }

    private static func transport(_ provider: Provider) -> ManagedInferenceCredentialStore.PrepareTransport {
        { method, url, body in
            let secret = "projects/1/secrets/synthetic-platform"
            if method == .get {
                return try read(url, secret: secret, provider: provider)
            }
            #expect(method == .post)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/\(secret):addVersion")
            let refusal = provider.refusals.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            if let refusal {
                return .write { .init(response: { throw ManagedCredentialVault.Failure.rejected(refusal) }, cancel: {}) }
            }
            provider.bodies.withLock { $0.append(body ?? Data()) }
            return .write {
                let version = provider.writes.withLock { count in
                    count += 1
                    return count
                }
                let fails = provider.failingWrites.withLock { remaining in
                    defer { remaining = max(0, remaining - 1) }
                    return remaining > 0
                }
                return .init(response: {
                    guard !fails else { throw ManagedCredentialVault.Failure.unavailable }
                    return Data(#"{"name":"projects/1/secrets/synthetic-platform/versions/\#(version)","state":"ENABLED"}"#.utf8)
                }, cancel: {})
            }
        }
    }

    static func provisioning(
        _ route: String,
        provider: Provider,
        on app: Application,
        source: Bool = true,
        allowances: [InferenceProvisioning.Allowance] = []
    ) throws -> InferenceProvisioning {
        let configuration = try configuration(route)
        var routes: [Data: InferenceConnectionService.Route] = [:]
        for route in configuration.routes {
            routes[Data(route.id.utf8)] = try route.registration(
                encryption: configuration.encryption, transport: transport(provider), hostedClient: HTTPClient.shared
            )
        }
        let read: InferenceProvisioning.ReadCredential = {
            provider.reads.withLock { $0 += 1 }
            return Data(key.utf8)
        }
        return try InferenceProvisioning(
            allowances: allowances,
            routes: configuration.routes.map(InferenceProvisioning.RouteRegistration.init),
            service: InferenceConnectionService(database: app.db, authorization: AuthorizationService(), routes: routes),
            readCredential: source ? read : nil,
            access: .deploymentProvisioning(configuration: nil, environment: Self.provisioningEnvironment),
            longestWrite: .zero
        )
    }

    static func withApp(teams: [UUID] = [lab, sleep], _ body: @escaping @Sendable (Application) async throws -> Void) async throws {
        try await TeamFixtures.withApp { app in
            for (index, id) in teams.enumerated() {
                try await Group(name: "Team \(index)", icon: TeamSettings.defaultIcon, id: id).create(on: app.db)
            }
            try await body(app)
        }
    }

    static func strings(_ column: String, on app: Application, _ query: SQLQueryString) async throws -> [String] {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw(query).all().map { try $0.decode(column: column, as: String.self) }
    }

    static func auditActions(on app: Application) async throws -> [String] {
        try await strings("action", on: app, """
            SELECT action FROM audit_events WHERE actor_subject = 'inference-provisioning' ORDER BY action
            """)
    }

    /// Changes that an administrator could make: the assignment of Lab and the default grant of Sleep are revoked.
    private static func revokeLabAssignmentAndSleepGrant(_ provisioning: InferenceProvisioning, on app: Application) async throws {
        let credentialID = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
        let assignment = IntegrationCredentialRepository.Assignment(
            id: InferenceProvisioning.assignmentID(credentialID: credentialID, groupID: Self.lab),
            credentialID: credentialID,
            groupID: Self.lab
        )
        try await provisioning.service.changePlatformCredential(
            .revokeAssignment(assignment), route: try reviewed(provisioning), access: provisioning.access
        )
        let selection = try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase))
        _ = try await provisioning.service.setPlatformDefaultEligibility(
            .init(groupID: Self.sleep, defaultRevision: selection.revision, expectedSequence: 1, eligible: false),
            access: provisioning.access
        )
    }

    private static func reviewed(_ provisioning: InferenceProvisioning) throws -> InferenceConnectionService.ReviewedCredentialRoute {
        .init(id: "gateway", generation: 1, evidenceSHA256: try #require(provisioning.routes.first).evidenceSHA256)
    }

    @Test
    func theFirstRunRegistersImportsAssignsAndSelectsTheDefault() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab, Self.sleep, Self.absent])
            let report = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(report.registrations == [.registered])
            #expect(report.credentials == [.imported])
            #expect(report.assignments == 2)
            #expect(report.defaultSelected)
            #expect(report.eligibilityGrants == 2)
            #expect(report.missingTeams == [Self.absent])
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.writes.withLock { $0 } == 1)

            let credentialID = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            #expect(try await Self.strings("state", on: app, """
                SELECT state FROM integration_credential_versions WHERE credential_id = \(bind: credentialID)
                """) == ["active"])
            #expect(try await Self.strings("route_id", on: app, """
                SELECT route_id FROM inference_platform_default WHERE route_generation = 1
                """) == ["gateway"])
            #expect(try await Self.auditActions(on: app) == [
                "inference.platform.default.changed",
                "inference.platform.default.eligibility.changed", "inference.platform.default.eligibility.changed",
                "integration.credential.assigned", "integration.credential.assigned",
                "integration.platform.credential.activated", "integration.platform.credential.created"
            ])
            // The provider receives the sealed key only.
            let bodies = provider.bodies.withLock { $0 }
            #expect(bodies.count == 1)
            #expect(bodies.allSatisfy { !String(decoding: $0, as: UTF8.self).contains(Self.key) })
        }
    }

    @Test
    func laterRunsChangeNothingAndDoNotReadTheSource() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab, Self.sleep])
            _ = try await Self.provisioning(route, provider: provider, on: app).run()
            let events = try await Self.auditActions(on: app)
            let report = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.kept]))
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.writes.withLock { $0 } == 1)
            #expect(try await Self.auditActions(on: app) == events)
        }
    }

    @Test
    func administratorChangesStay() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab, Self.sleep])
            let provisioning = try Self.provisioning(route, provider: provider, on: app)
            _ = try await provisioning.run()
            try await Self.revokeLabAssignmentAndSleepGrant(provisioning, on: app)
            let report = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(report == .init(registrations: [.unchanged], credentials: [.kept]))
            let active = try await Self.strings("group_id", on: app, """
                SELECT group_id FROM integration_credential_assignments WHERE revocation_audit_id IS NULL
                """)
            #expect(active.map { $0.lowercased() } == [Self.sleep.uuidString.lowercased()])

            let versions = try await Self.strings("id", on: app, "SELECT id FROM integration_credential_versions WHERE state = 'active'")
            try await provisioning.service.changePlatformCredential(
                .revoke(
                    id: InferenceProvisioning.credentialID(routeID: "gateway", generation: 1),
                    expected: .init(active: UUID(uuidString: try #require(versions.first)), pending: nil)
                ),
                route: try Self.reviewed(provisioning),
                access: provisioning.access
            )
            let revoked = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(revoked == .init(registrations: [.unchanged], credentials: [.revoked]))
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func aNewRouteGenerationCarriesTheKeyOverAndTheDefaultFollows() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            _ = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app).run()
            let registrationIDs = try await Self.strings("id", on: app, """
                SELECT id FROM inference_route_registrations WHERE route_id = 'gateway' AND generation = 1
                """)
            let registrationID = try #require(registrationIDs.first)
            #expect(registrationIDs.count == 1 && UUID(uuidString: registrationID) != nil)
            let next = Self.routeJSON(teams: [Self.lab, Self.sleep], generation: 2, model: "gateway-model-2")
            let report = try await Self.provisioning(next, provider: provider, on: app).run()
            #expect(report.registrations == [.advanced])
            #expect(try await Self.strings("id", on: app, """
                SELECT id FROM inference_route_registrations WHERE route_id = 'gateway' AND generation = 2
                """) == [registrationID])
            #expect(report.credentials == [.carried])
            #expect(report.assignments == 2)
            #expect(report.defaultSelected)
            #expect(report.eligibilityGrants == 2)
            // The second generation's credential holds the first one's key; the source is read once.
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.vaultReads.withLock { $0 } == [1])
            #expect(try await Self.strings("route_id", on: app, """
                SELECT route_id FROM inference_platform_default WHERE route_generation = 2
                """) == ["gateway"])
        }
    }
}
