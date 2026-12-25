// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Vapor


/// The database operator's step after schema initialization: it creates the initial teams and applies the inference
/// routes of the deployment, as `InferenceProvisioning` describes. It uses the schema owner's login, which alone may
/// register routes, and is not exposed through HTTP. The output names counts and team names, never identities or keys.
/// A write that the secret store refused fails the command after its report, so the operator Job fails and the sync
/// retries it.
struct ProvisionInferenceCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    enum Failure: Error, CustomStringConvertible {
        case refused

        var description: String {
            "The secret store refused an inference credential write; the next run writes again."
        }
    }

    static let name = "provision-inference"

    let auditConfiguration: AuditConfiguration

    var help: String {
        "Create the initial teams and register the deployment's inference routes, provider key and platform default."
    }

    private static func printCredentials(_ credentials: [InferenceProvisioning.Credential], on console: any Console) {
        for (outcome, count) in [
            ("imported", credentials.count { $0 == .imported }), ("recovered", credentials.count { $0 == .recovered }),
            ("carried over from the previous generation", credentials.count { $0 == .carried }),
            ("kept", credentials.count { $0 == .kept }), ("revoked by an administrator", credentials.count { $0 == .revoked }),
            ("without a credential source", credentials.count { $0 == .noSource })
        ] where count > 0 {
            console.print("Inference credentials \(outcome): \(count).")
        }
        let previousRevoked = credentials.count { $0 == .previousRevoked }
        if previousRevoked > 0 {
            console.warning("""
                Inference routes without a provisioned credential, because an administrator revoked the previous generation's: \
                \(previousRevoked). A platform administrator registers one.
                """)
        }
        let unconfirmed = credentials.count { $0 == .unconfirmed }
        if unconfirmed > 0 {
            console.warning("""
                Inference credentials with an unconfirmed provider write that could not be recovered: \(unconfirmed). \
                A platform administrator revokes each and registers a credential.
                """)
        }
        for case let .refused(code) in credentials {
            let hint = ["ResourceExistsException", "InvalidRequestException"].contains(code)
                ? " A secret with the credential's name may exist, for example one scheduled for deletion; delete it without recovery."
                : " The next run writes again."
            console.warning("Inference credential write refused by the secret store with \(code).\(hint)")
        }
    }

    /// Names the listed initial teams that the route binds but that no team has the identifier of, such as a team with
    /// the name that existed before it was listed.
    private static func warnAboutMissingTeams(_ missing: Set<UUID>, teams: InitialTeams?, on console: any Console) {
        guard !missing.isEmpty else {
            return
        }
        let names = (teams?.teams ?? []).map(\.name).filter { missing.contains(InitialTeams.id(name: $0)) }
        let unlisted = missing.count - names.count
        let listed = names.map { "\"\($0)\"" }.joined(separator: ", ")
        console.warning("""
            Inference route teams that do not exist: \(missing.count)\(names.isEmpty ? "" : ", initial teams \(listed)")\
            \(unlisted > 0 ? ", \(unlisted) not in INITIAL_TEAMS" : ""). A team that existed under its name before it was \
            listed keeps another identifier and is not reached.
            """)
    }

    /// Prints the report of a run and fails after it when the secret store refused a write.
    static func conclude(_ report: InferenceProvisioning.Report, allowances: Int, teams: InitialTeams?, on console: any Console) throws {
        console.print("Inference allowances: \(allowances) set.")
        let registrations = report.registrations
        console.print("""
            Inference routes: \(registrations.count { $0 == .registered }) registered, \
            \(registrations.count { $0 == .advanced }) advanced, \(registrations.count { $0 == .unchanged }) unchanged.
            """)
        printCredentials(report.credentials, on: console)
        console.print("""
            Inference assignments: \(report.assignments) created; default \(report.defaultSelected ? "selected" : "unchanged"); \
            \(report.eligibilityGrants) teams granted the default.
            """)
        warnAboutMissingTeams(report.missingTeams, teams: teams, on: console)
        // A refusal changed nothing; failing the Job lets the sync run it again instead of waiting for the next sync.
        if report.credentials.contains(where: { if case .refused = $0 { true } else { false } }) {
            throw Failure.refused
        }
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let application = context.application
        let environment = ProcessInfo.processInfo.environment
        let teams = try InitialTeams.configured(invitations: .configured(environment: environment), environment: environment)
        if let teams {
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
        try Self.conclude(report, allowances: provisioning.allowances.count, teams: teams, on: context.console)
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
