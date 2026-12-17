//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


extension Controller {
    func listPlatformTeams(_ input: Operations.ListPlatformTeams.Input) async throws -> Operations.ListPlatformTeams.Output {
        let after = try input.query.afterGroupId.map { try $0.requireId() }
        let limit = input.query.limit ?? 50
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid team page size") }
        let page = try await groupService.listPlatformTeams(after: after, limit: limit)
        return .ok(.init(body: .json(.init(
            teams: try page.teams.map(Components.Schemas.Team.init), nextAfterGroupId: page.next?.uuidString
        ))))
    }

    func createTeam(_ input: Operations.CreateTeam.Input) async throws -> Operations.CreateTeam.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let team = try await groupService.createTeam(name: body.name, icon: body.icon)
        return .created(.init(body: .json(try .init(team))))
    }

    func updateTeam(_ input: Operations.UpdateTeam.Input) async throws -> Operations.UpdateTeam.Output {
        let groupID = try input.path.groupId.requireId()
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let team = try await groupService.updateTeam(id: groupID, name: body.name, icon: body.icon)
        return .ok(.init(body: .json(try .init(team))))
    }
}
