//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


extension GroupService {
    /// The changed fields as JSON with sorted keys, such as `{"name":{"from":"Lab","to":"Renamed Lab"}}`.
    private static func settingsChange(_ changed: [String: [String: String]]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(changed), as: UTF8.self)
    }

    /// A page of all teams in ascending ID order, for platform administrators. The cursor and the page size are
    /// checked after the authorization.
    func listPlatformTeams(after cursor: String?, limit: Int) async throws -> (teams: [Group], next: UUID?) {
        let access = try await authorizationService.preparePlatformAdministration(role: authorizationService.platformAdminRole)
        let after = try cursor.map { try $0.requireId() }
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid team page size") }
        let page = try await repository.page(after: after, limit: limit)
        _ = try access.currentActor()
        return page
    }

    /// Creates a team, for platform administrators. The team has no members.
    func createTeam(name input: String, icon: String?) async throws -> Group {
        let access = try await authorizationService.preparePlatformAdministration(role: authorizationService.platformAdminRole)
        let name = try TeamSettings.name(input)
        let icon = try icon.map(TeamSettings.icon) ?? TeamSettings.defaultIcon
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            try await GroupRepository.lockNames(on: transaction)
            try await GroupRepository.requireAvailable(name: name, on: transaction)
            let actor = try access.currentActor()
            let group = Group(name: name, icon: icon)
            try await group.create(on: transaction)
            let id = try group.requireId()
            try await AuditRepository.recordMutation(
                .init(context: actor, action: .teamCreated, scope: .group(groupID: id), target: .init(id: id)), on: transaction
            )
            return group
        }
    }

    /// Changes a team's name or icon. Administrators of the team and platform administrators change the icon; only
    /// platform administrators send a name. A value equal to the stored one changes nothing. The body is checked after
    /// the authorization, so a caller without authority learns nothing from it.
    func updateTeam(id: UUID, name nameInput: String?, icon iconInput: String?) async throws -> Group {
        let access = try await authorizationService.prepareTeamAdministration(groupID: id, platformOnly: nameInput != nil)
        guard nameInput != nil || iconInput != nil else { throw ServerError.badRequest("Send a name or an icon") }
        let name = try nameInput.map(TeamSettings.name)
        let icon = try iconInput.map(TeamSettings.icon)
        return try await groupEffect(id) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, isolationEstablished: true)
            let group = administration.group
            // The audit event records each changed field with its previous and new value.
            var changed: [String: [String: String]] = [:]
            if let name, !name.utf8.elementsEqual(group.name.utf8) {
                try await GroupRepository.lockNames(on: transaction)
                try await GroupRepository.requireAvailable(name: name, on: transaction, except: id)
                changed["name"] = ["from": group.name, "to": name]
                group.name = name
            }
            if let icon, !icon.utf8.elementsEqual(group.icon.utf8) {
                changed["icon"] = ["from": group.icon, "to": icon]
                group.icon = icon
            }
            guard !changed.isEmpty else {
                return group
            }
            try await group.update(on: transaction)
            try await AuditRepository.recordMutation(
                .init(
                    context: administration.actor,
                    action: .teamSettingsChanged,
                    scope: .group(groupID: id),
                    target: .init(id: id, version: Self.settingsChange(changed))
                ),
                on: transaction
            )
            return group
        }
    }
}
