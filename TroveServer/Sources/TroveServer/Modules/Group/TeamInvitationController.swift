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
    func listTeamInvitations(_ input: Operations.ListTeamInvitations.Input) async throws -> Operations.ListTeamInvitations.Output {
        let page = try await groupService.listInvitations(
            groupID: try input.path.groupId.requireId(),
            all: input.query.state == .all,
            before: input.query.before,
            limit: input.query.limit ?? 50
        )
        let now = Date()
        return .ok(.init(body: .json(.init(
            items: page.invitations.map { .init($0, at: now) }, nextBefore: page.next?.uuidString
        ))))
    }

    func createTeamInvitation(_ input: Operations.CreateTeamInvitation.Input) async throws -> Operations.CreateTeamInvitation.Output {
        let groupID = try input.path.groupId.requireId()
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let invitation = try await groupService.createInvitation(
            groupID: groupID, identity: body.identity, role: .init(body.role), expiresAt: body.expiresAt
        )
        return .created(.init(body: .json(.init(invitation, at: Date()))))
    }

    func revokeTeamInvitation(_ input: Operations.RevokeTeamInvitation.Input) async throws -> Operations.RevokeTeamInvitation.Output {
        let invitation = try await groupService.revokeInvitation(
            groupID: try input.path.groupId.requireId(), invitationID: try input.path.invitationId.requireId()
        )
        return .ok(.init(body: .json(.init(invitation, at: Date()))))
    }

    func listTeamInvitationCandidates(
        _ input: Operations.ListTeamInvitationCandidates.Input
    ) async throws -> Operations.ListTeamInvitationCandidates.Output {
        let people = try await groupService.invitationCandidates(groupID: try input.path.groupId.requireId(), query: input.query.query)
        return .ok(.init(body: .json(.init(people: people.map {
            .init(displayName: $0.displayName, identity: $0.identity, email: $0.email)
        }))))
    }

    func getTeamInvitationPolicy(_ input: Operations.GetTeamInvitationPolicy.Input) async throws -> Operations.GetTeamInvitationPolicy.Output {
        try authorizationService.checkIsResearcher()
        let settings = groupService.invitationSettings
        return .ok(.init(body: .json(.init(identityKind: .init(settings.kind), allowedDomains: settings.allowedDomains))))
    }

    func acceptTeamInvitations(_ input: Operations.AcceptTeamInvitations.Input) async throws -> Operations.AcceptTeamInvitations.Output {
        let acceptance = try await groupService.acceptInvitations()
        return .ok(.init(body: .json(.init(
            identityKind: .init(acceptance.kind),
            identity: acceptance.identity,
            accepted: acceptance.accepted.map {
                .init(invitationId: $0.invitationID.uuidString, groupId: $0.groupID.uuidString, role: .init($0.role))
            }
        ))))
    }
}
