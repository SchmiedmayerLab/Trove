//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Vapor


/// Gives an account of a local stack a team membership, and optionally study access.
/// Registered only in the development environment; it runs with the database credentials of the server.
struct SeedTeamMembershipCommand: AsyncCommand {
    struct Signature: CommandSignature {
        private static let grantKinds = AuthContext.StudyGrant.allCases.map(\.rawValue).joined(separator: ", ")

        @Option(name: "team", help: "Team name. A team with this name is created when none exists.") var team: String?
        @Option(name: "account", help: "User name of the account in the researcher realm.") var account: String?
        @Option(name: "role", help: "Team role: admin or researcher.") var role: String?
        @Option(name: "study", help: "ID of a study of the team to grant access to.") var study: String?
        @Option(name: "grants", help: "Comma-separated grants: \(Self.grantKinds).") var grants: String?
    }

    static let name = "seed-team-membership"

    let auditConfiguration: AuditConfiguration

    var help: String {
        "Development only. Give an account a team membership and study grants it lacks. Each change is audited with a system actor."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let team = signature.team, !team.isEmpty, let account = signature.account, !account.isEmpty else {
            throw ServerError.badRequest("A team and an account are required")
        }
        // Required, so that granting study access never changes a role by default.
        guard let role = signature.role.flatMap(AuthContext.GroupRole.init(rawValue:)) else {
            throw ServerError.badRequest("The role must be admin or researcher")
        }
        let study = try signature.study.map { value in
            guard let id = UUID(uuidString: value) else { throw ServerError.badRequest("The study must be a UUID") }
            return id
        }
        let grants = try Set((signature.grants ?? "").split(separator: ",").map { value in
            guard let grant = AuthContext.StudyGrant(rawValue: value.trimmingCharacters(in: .whitespaces)) else {
                throw ServerError.badRequest("Unknown study grant: \(value)")
            }
            return grant
        })
        let keycloak = try KeycloakClient(application: context.application, config: KeycloakConfiguration())
        let member = try await keycloak.researcherAccount(named: account)
        let outcome = try await TeamMembershipSeed(
            database: context.application.db(.psql), auditContext: .developmentSeed(configuration: auditConfiguration)
        )
        .seed(team: team, member: member, role: role, study: study, grants: grants)
        let membership = switch outcome.membership {
        case .added: "Added \(account) as \(role.rawValue)."
        case .existing: "\(account) is already a member and keeps its role."
        case .removed: "\(account) was removed from the team and was not added again."
        }
        let lines: [String?] = [
            outcome.teamCreated ? "Created team \(team)." : nil,
            membership,
            outcome.grantsAdded.isEmpty ? nil : "Granted \(outcome.grantsAdded.map(\.rawValue).joined(separator: ", "))."
        ]
        context.console.print(lines.compactMap(\.self).joined(separator: " "))
    }
}
