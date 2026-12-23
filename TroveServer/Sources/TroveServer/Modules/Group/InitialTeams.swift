//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Vapor


/// The teams that a deployment names in `INITIAL_TEAMS`, each with the identities of its first administrators.
///
/// The value is a JSON array such as `[{"name": "Lab", "administrators": ["jdoe"]}]`. At start, the server creates each
/// named team that it has not provisioned before, with a pending administrator invitation for each listed identity, and
/// records the name in `initial_teams`. A recorded name is never provisioned again, so a team that an administrator
/// renamed is not created again, and later changes of its members go through team administration.
///
/// A created team's identifier is the name-based UUID of `id(name:)`, so a deployment can name the team in reviewed
/// configuration, such as the teams of an inference route, before the server creates it.
struct InitialTeams: Sendable {
    struct Team: Equatable, Sendable {
        /// The name as `TeamSettings.name` stores it.
        let name: String
        /// The identities as `TeamInvitationSettings.normalized` stores them, in the configured order.
        let administrators: [String]
    }

    /// What one start did with a configured team.
    enum Outcome: Hashable, Sendable {
        /// The team was created with this many invitations.
        case created(invitations: Int)
        /// A team with the name existed before; it was recorded, audited as `team.initial.recorded`, and left unchanged.
        case existing
        /// The name was provisioned at an earlier start.
        case provisioned
    }

    enum Failure: Error, CustomStringConvertible {
        case invalid(String)

        var description: String {
            switch self {
            case let .invalid(reason): "Invalid INITIAL_TEAMS: \(reason)"
            }
        }
    }

    private struct Entry: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case name, administrators
        }

        let name: String
        let administrators: [String]
    }

    static let maximumTeams = 50
    static let maximumAdministrators = 20

    /// The namespace of `id(name:)`. OpenTofu derives the same identifiers with `uuidv5(namespace, name)`.
    static let namespace = UUID(uuidString: "1b671a64-40d5-491e-99b0-da01ff1f3341")! // swiftlint:disable:this force_unwrapping

    let teams: [Team]
    let kind: TeamInvitationSettings.Kind

    /// Validates the configured teams under the deployment's invitation settings. Team names follow `TeamSettings.name`
    /// and differ in Unicode NFC; each team lists 1 to 20 distinct identities of the deployment's identity kind, and an
    /// identity with `@` needs a listed domain when the deployment lists domains.
    init(json bytes: Data, invitations: TeamInvitationSettings) throws {
        let entries: [Entry]
        do {
            entries = try InferenceJSON.decode([InferenceJSON.Object<Entry>].self, from: bytes).map(\.value)
        } catch {
            throw Failure.invalid("expected a JSON array of objects with a name and administrators")
        }
        guard entries.count <= Self.maximumTeams else { throw Failure.invalid("at most \(Self.maximumTeams) teams") }
        var teams: [Team] = []
        for (index, entry) in entries.enumerated() {
            let position = "team \(index + 1)"
            guard let name = try? TeamSettings.name(entry.name) else {
                throw Failure.invalid("\(position) needs a name of 1 to 100 visible characters, single spaces and no slash")
            }
            guard !teams.contains(where: { TeamSettings.collide($0.name, name) }) else {
                throw Failure.invalid("\(position) repeats the name of another team")
            }
            guard (1...Self.maximumAdministrators).contains(entry.administrators.count) else {
                throw Failure.invalid("\(position) lists 1 to \(Self.maximumAdministrators) administrators")
            }
            teams.append(.init(name: name, administrators: try Self.administrators(entry.administrators, of: position, invitations: invitations)))
        }
        self.teams = teams
        self.kind = invitations.kind
    }

    private static func administrators(_ values: [String], of position: String, invitations: TeamInvitationSettings) throws -> [String] {
        var administrators: [String] = []
        for value in values {
            guard let identity = TeamInvitationSettings.normalized(value, kind: invitations.kind) else {
                let expected = invitations.kind == .email ? "email addresses" : "account names"
                throw Failure.invalid("\(position) lists administrators that are not \(expected) in ASCII")
            }
            if let domain = TeamInvitationSettings.domain(of: identity), !invitations.allowedDomains.isEmpty {
                guard invitations.allowedDomains.contains(domain) else {
                    throw Failure.invalid("\(position) lists an administrator outside TEAM_INVITATION_DOMAINS")
                }
            }
            guard !administrators.contains(identity) else { throw Failure.invalid("\(position) lists an administrator twice") }
            administrators.append(identity)
        }
        return administrators
    }

    /// The identifier of the team that the server creates for a name as `TeamSettings.name` stores it.
    static func id(name: String) -> UUID {
        .nameBased(namespace: namespace, name: name)
    }

    /// Reads `INITIAL_TEAMS` for a serving start; other commands, such as `migrate`, provision nothing and do not read it.
    static func configured(
        for environment: Environment,
        invitations: @autoclosure () throws -> TeamInvitationSettings,
        variables: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> InitialTeams? {
        guard environment.isServing else {
            return nil
        }
        return try configured(invitations: invitations(), environment: variables)
    }

    /// Reads `INITIAL_TEAMS`. An unset or empty value names no team.
    static func configured(
        invitations: TeamInvitationSettings, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> InitialTeams? {
        guard let value = environment["INITIAL_TEAMS"], !value.isEmpty else {
            return nil
        }
        return try .init(json: Data(value.utf8), invitations: invitations)
    }

    /// Provisions each team in its own transaction and returns the outcome of each, in the configured order.
    ///
    /// The names lock of `GroupRepository` serializes concurrent starts, so of several replicas exactly one creates a team.
    /// A created team gets a pending invitation with the role `admin` for each listed identity, which lasts the longest
    /// invitation lifetime. The team, each invitation and the record are written in one transaction, audited with
    /// `auditContext`. A team with the name that the server did not create is recorded, audited as `team.initial.recorded`
    /// in its scope, and left unchanged.
    func provision(on database: any Database, auditContext: AuditEvent.Context) async throws -> [Outcome] {
        var outcomes: [Outcome] = []
        for team in teams {
            outcomes.append(try await provision(team, on: database, auditContext: auditContext))
        }
        return outcomes
    }

    private func provision(_ team: Team, on database: any Database, auditContext: AuditEvent.Context) async throws -> Outcome {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            try await TeamRows.useReadCommitted(on: transaction)
            try await GroupRepository.lockNames(on: transaction)
            let recorded = try await sql.raw("SELECT name FROM initial_teams WHERE name = \(bind: team.name)").first()
            guard recorded == nil else {
                return .provisioned
            }
            let now = try await TeamRows.currentTime(on: sql)
            let outcome: Outcome
            let groups = try await Group.query(on: transaction).all()
            if let existing = groups.first(where: { TeamSettings.collide($0.name, team.name) }) {
                let id = try existing.requireId()
                try await AuditRepository.recordMutation(
                    .init(context: auditContext, action: .teamInitialRecorded, scope: .group(groupID: id), target: .init(id: id)),
                    on: transaction
                )
                outcome = .existing
            } else {
                try await create(team, at: now, on: transaction, auditContext: auditContext)
                outcome = .created(invitations: team.administrators.count)
            }
            try await sql.raw("INSERT INTO initial_teams (name, provisioned_at) VALUES (\(bind: team.name), \(bind: now))").run()
            return outcome
        }
    }

    private func create(_ team: Team, at now: Date, on transaction: any Database, auditContext: AuditEvent.Context) async throws {
        let group = Group(name: team.name, icon: TeamSettings.defaultIcon)
        group.id = Self.id(name: team.name)
        try await group.create(on: transaction)
        let id = try group.requireId()
        try await AuditRepository.recordMutation(
            .init(context: auditContext, action: .teamCreated, scope: .group(groupID: id), target: .init(id: id)), on: transaction
        )
        let expiresAt = now.addingTimeInterval(GroupService.maximumInvitationLifetime)
        for identity in team.administrators {
            let request = TeamInvitationRepository.Request(
                identity: identity, kind: kind, role: .admin, group: id, createdAt: now, expiresAt: expiresAt
            )
            let invitation = try await TeamInvitationRepository.insert(request, by: auditContext.actor, on: transaction)
            try await AuditRepository.recordMutation(
                .init(
                    context: auditContext,
                    action: .teamInvitationCreated,
                    scope: .group(groupID: id),
                    target: .init(id: invitation.id, version: AuthContext.GroupRole.admin.rawValue)
                ),
                on: transaction
            )
        }
    }
}
