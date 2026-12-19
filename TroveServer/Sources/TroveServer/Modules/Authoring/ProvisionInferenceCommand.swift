// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Vapor


/// The database operator's step after schema initialization: it creates the initial teams and applies the inference
/// routes of the deployment, as `InferenceProvisioning` describes. It uses the schema owner's login, which alone may
/// register routes, and is not exposed through HTTP. The output names counts, never identities or keys.
struct ProvisionInferenceCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    static let name = "provision-inference"

    let auditConfiguration: AuditConfiguration

    var help: String {
        "Create the initial teams and register the deployment's inference routes, provider key and platform default."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let application = context.application
        let environment = ProcessInfo.processInfo.environment
        if let teams = try InitialTeams.configured(invitations: .configured(environment: environment), environment: environment) {
            let outcomes = try await teams.provision(on: application.db, auditContext: .initialTeams(configuration: auditConfiguration))
            let created = outcomes.filter { if case .created = $0 { true } else { false } }.count
            context.console.print("Initial teams: \(created) created, \(outcomes.count - created) provisioned or recorded before.")
        }
        guard let configuration = try InferenceServingConfiguration.load(environment: environment) else {
            context.console.print("Inference: no routes are configured.")
            return
        }
        let service = try configuration.provisioningService(application: application, environment: environment)
        let provisioning = try InferenceProvisioning(
            allowances: InferenceProvisioning.Allowance.configured(environment: environment),
            routes: configuration.routes.map(InferenceProvisioning.RouteRegistration.init),
            service: service,
            readCredential: InferenceCredentialSource.configured(application: application, environment: environment),
            access: .deploymentProvisioning(configuration: auditConfiguration, environment: application.environment)
        )
        let report = try await provisioning.run()
        context.console.print("Inference allowances: \(provisioning.allowances.count) set.")
        let registrations = report.registrations
        context.console.print("""
            Inference routes: \(registrations.count { $0 == .registered }) registered, \
            \(registrations.count { $0 == .advanced }) advanced, \(registrations.count { $0 == .unchanged }) unchanged.
            """)
        for (outcome, count) in [
            ("imported", report.credentials.count { $0 == .imported }), ("kept", report.credentials.count { $0 == .kept }),
            ("revoked by an administrator", report.credentials.count { $0 == .revoked }),
            ("without a credential source", report.credentials.count { $0 == .noSource })
        ] where count > 0 {
            context.console.print("Inference credentials \(outcome): \(count).")
        }
        let unconfirmed = report.credentials.count { $0 == .unconfirmed }
        if unconfirmed > 0 {
            context.console.warning("""
                Inference credentials with an unconfirmed provider write: \(unconfirmed). A platform administrator settles them.
                """)
        }
        context.console.print("""
            Inference assignments: \(report.assignments) created; default \(report.defaultSelected ? "selected" : "unchanged"); \
            \(report.eligibilityGrants) teams granted the default; \(report.missingTeams) route teams do not exist.
            """)
    }
}


extension InferenceServingConfiguration {
    /// The routes as the server registers them, for a provisioning run without platform administrators.
    func provisioningService(application: Application, environment: [String: String]) throws -> InferenceConnectionService {
        let needsGoogle = routes.contains { $0.secretProjectNumber != nil || $0.platformSecretProjectNumber != nil }
        let transport = needsGoogle ? try ManagedInferenceCredentialStore.gkeTransport(application: application) : nil
        let hostedClient = try HostedAuthoringTransport.makeClient(application: application)
        var registered: [Data: InferenceConnectionService.Route] = [:]
        for route in routes {
            registered[Data(route.id.utf8)] = try route.registration(
                encryption: encryption, transport: transport, hostedClient: hostedClient, environment: environment
            )
        }
        return InferenceConnectionService(database: application.db, authorization: AuthorizationService(), routes: registered)
    }
}
