// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension InferenceProvisioningTests {
    @Test
    func aDefaultThatAnAdministratorSelectedIsKept() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            _ = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app).run()
            // An administrator selects the route again, which records the administrator as the default's actor.
            let sql = try #require(app.db as? any SQLDatabase)
            let selection = try await InferencePlatformDefault.read(on: sql)
            let evidence = try #require(Self.configuration(Self.routeJSON(teams: [Self.lab])).routes.first).evidenceSHA256()
            let revision = UUID()
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await TeamRows.useReadCommitted(on: transaction)
                let receipt = try await AuditRepository.recordMutation(.init(
                    context: .init(actor: .init(issuer: TestApp.researcherIssuer, subject: TeamFixtures.platformAdministrator)),
                    action: .inferencePlatformDefaultChanged,
                    scope: .platform,
                    target: .init(id: revision, version: "\(selection.revision.uuidString.lowercased()):gateway:1:\(evidence)")
                ), on: transaction)
                try await sql.raw("""
                    UPDATE inference_platform_default SET revision = \(bind: revision), route_id = 'gateway', route_generation = 1,
                        audit_id = \(bind: receipt.id)
                    WHERE singleton = 1
                    """)
                    .run()
            }
            let next = Self.routeJSON(teams: [Self.lab], generation: 2)
            let report = try await Self.provisioning(next, provider: provider, on: app).run()
            #expect(report.credentials == [.imported])
            #expect(!report.defaultSelected)
            #expect(report.eligibilityGrants == 0)
            #expect(try await InferencePlatformDefault.read(on: sql).revision == revision)
        }
    }

    @Test
    func routeChangesWithoutTheirNextGenerationAreRefused() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            await #expect(throws: InferenceProvisioning.Failure.self) {
                try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            }
            _ = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app).run()
            for route in [Self.routeJSON(teams: [Self.lab], model: "changed"), Self.routeJSON(teams: [Self.lab], generation: 3)] {
                await #expect(throws: InferenceProvisioning.Failure.self) {
                    try await Self.provisioning(route, provider: provider, on: app).run()
                }
            }
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    @Test
    func withoutASourceOnlyTheRouteIsRegistered() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app, source: false).run()
            #expect(report == .init(registrations: [.registered], credentials: [.noSource]))
            #expect(try await Self.strings("id", on: app, "SELECT id FROM integration_credentials").isEmpty)
            #expect(try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase)).routeID == nil)
        }
    }

    @Test
    func anUnconfirmedWriteIsLeftToAnAdministrator() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            provider.failingWrites.withLock { $0 = 1 }
            let route = Self.routeJSON(teams: [Self.lab])
            let first = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(first == .init(registrations: [.registered], credentials: [.unconfirmed]))
            let second = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(second == .init(registrations: [.unchanged], credentials: [.unconfirmed]))
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.writes.withLock { $0 } == 1)
        }
    }

    @Test
    func initialTeamsHaveTheIdentifiersThatOpenTofuDerives() throws {
        // tofu console: uuidv5("1b671a64-40d5-491e-99b0-da01ff1f3341", "Lab")
        #expect(InitialTeams.id(name: "Lab") == UUID(uuidString: "96e143f8-bcb0-5dea-9614-309f83667f04"))
        // RFC 9562 name-based UUID of www.example.com in the DNS namespace.
        let dns = try #require(UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8"))
        #expect(UUID.nameBased(namespace: dns, name: "www.example.com") == UUID(uuidString: "2ed6657d-e927-568b-95e1-2665a8aea6a2"))
    }

    @Test(arguments: [
        ["TroveServer"], ["TroveServer", "serve"], ["TroveServer", "migrate", "--yes"], ["TroveServer", "serve", "--hostname", "provision-inference"]
    ])
    func onlyTheProvisioningCommandHoldsTheProvisioningAuthority(arguments: [String]) throws {
        #expect(throws: ServerError.self) {
            try PlatformAdministrationAccess.deploymentProvisioning(
                configuration: nil, environment: Environment(name: "production", arguments: arguments)
            )
        }
        let access = try PlatformAdministrationAccess.deploymentProvisioning(configuration: nil, environment: Self.provisioningEnvironment)
        #expect(try access.currentActor().actor.subject == "inference-provisioning")
    }

    @Test
    func theGoogleSourceReadsTheLatestVersion() async throws {
        let resource = try ManagedCredentialVault.Resource(projectNumber: 7, secretID: "gateway-key")
        let value = try await InferenceCredentialSource.latestVersion(of: resource) { method, url, body in
            #expect(method == .get)
            #expect(body == nil)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/projects/7/secrets/gateway-key/versions/latest:access")
            let payload = Data(Self.key.utf8).base64EncodedString()
            return { .init(response: { Data(#"{"name":"projects/7/secrets/gateway-key/versions/3","payload":{"data":"\#(payload)"}}"#.utf8) }, cancel: {}) }
        }
        #expect(value == Data(Self.key.utf8))
        await #expect(throws: ManagedCredentialVault.Failure.self) {
            try await InferenceCredentialSource.latestVersion(of: resource) { _, _, _ in
                { .init(response: { Data(#"{"name":"projects/7/secrets/other/versions/3","payload":{"data":""}}"#.utf8) }, cancel: {}) }
            }
        }
    }

    @Test
    func theOperatorSetsTheConfiguredDailyAllowances() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let route = Self.routeJSON(teams: [Self.lab])
            let first = InferenceProvisioning.Allowance(id: "gateway-allowance", dailyInput: 1_000_000, dailyOutput: 100_000)
            _ = try await Self.provisioning(route, provider: provider, on: app, allowances: [first]).run()
            let changed = InferenceProvisioning.Allowance(id: "gateway-allowance", dailyInput: 2_000_000, dailyOutput: 200_000)
            _ = try await Self.provisioning(route, provider: provider, on: app, allowances: [changed]).run()
            let limits = try await Self.strings("limits", on: app, """
                SELECT id || ':' || CAST(daily_input AS TEXT) || ':' || CAST(daily_output AS TEXT) AS limits
                FROM hosted_authoring_allowance_limits
                """)
            #expect(limits == ["gateway-allowance:2000000:200000"])
        }
    }

    @Test
    func allowanceSettingsAreValidated() throws {
        let valid = #"[{"id":"deployment-provider","dailyInput":1000,"dailyOutput":100}]"#
        #expect(try InferenceProvisioning.Allowance.configured(environment: ["INFERENCE_ALLOWANCE_LIMITS": valid]) == [
            .init(id: "deployment-provider", dailyInput: 1000, dailyOutput: 100)
        ])
        #expect(try InferenceProvisioning.Allowance.configured(environment: [:]).isEmpty)
        for invalid in [
            "{}", "[{}]", #"[{"id":"Upper","dailyInput":1,"dailyOutput":1}]"#, #"[{"id":"a","dailyInput":0,"dailyOutput":1}]"#,
            #"[{"id":"a","dailyInput":1,"dailyOutput":1,"extra":1}]"#,
            #"[{"id":"a","dailyInput":1,"dailyOutput":1},{"id":"a","dailyInput":2,"dailyOutput":2}]"#
        ] {
            #expect(throws: InferenceProvisioning.Failure.self) {
                try InferenceProvisioning.Allowance.configured(environment: ["INFERENCE_ALLOWANCE_LIMITS": invalid])
            }
        }
    }

    /// What terraform/modules/inference-provider renders for an AWS deployment with the initial team Lab.
    @Test
    func theServerAcceptsTheRouteThatOpenTofuRenders() throws {
        // swiftlint:disable line_length
        let routes = #"""
            {"routes":[{"dataHandlingPolicy":"Requests stay within the institution's agreement <with> the provider.","endpoint":"https://gateway.example.edu/v1","generation":1,"id":"provider","inputBytes":262144,"inputTokens":131072,"model":"gpt-example","outputBytes":131072,"outputTokens":32768,"platformAWSSecret":{"accountID":"111122223333","partition":"aws","region":"us-west-2","secretNamespace":"trove-dev-inference-platform"},"platformTeamIDs":["96e143f8-bcb0-5dea-9614-309f83667f04"],"revision":"generation-1","storeResponses":false,"timeoutSeconds":120,"upstreamAllowanceID":"deployment-provider","wireBytes":524288}],"version":1}
            """#
        // swiftlint:enable line_length
        let keyring = #"{"version":1,"currentKeyID":"k","keys":[{"id":"k","keyBase64":"\#(Data(repeating: 7, count: 32).base64EncodedString())"}]}"#
        let configuration = try InferenceServingConfiguration(routeBytes: Data(routes.utf8), keyBytes: Data(keyring.utf8))
        let route = try #require(configuration.routes.first)
        let workload = [
            "AWS_ROLE_ARN": "arn:aws:iam::111122223333:role/trove-dev-database-operator",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/var/run/secrets/eks.amazonaws.com/serviceaccount/token"
        ]
        let registration = try route.registration(
            encryption: configuration.encryption, transport: nil, hostedClient: HTTPClient.shared, environment: workload
        )
        #expect(registration.platformTeams == [Self.lab])
        #expect(registration.platformCredentialVault != nil)
        #expect(try InferenceProvisioning.Allowance.configured(environment: [
            "INFERENCE_ALLOWANCE_LIMITS": #"[{"dailyInput":5000000,"dailyOutput":1000000,"id":"deployment-provider"}]"#
        ]) == [.init(id: route.upstreamAllowanceID, dailyInput: 5_000_000, dailyOutput: 1_000_000)])
    }
}
