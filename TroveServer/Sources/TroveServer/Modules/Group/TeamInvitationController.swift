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
        return .ok(.init(body: .json(.init(
            items: page.invitations.map(Components.Schemas.TeamInvitation.init), nextBefore: page.next?.uuidString
        ))))
    }

    func createTeamInvitation(_ input: Operations.CreateTeamInvitation.Input) async throws -> Operations.CreateTeamInvitation.Output {
        let groupID = try input.path.groupId.requireId()
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let invitation = try await groupService.createInvitation(
            groupID: groupID, identity: body.identity, role: .init(body.role), expiresAt: body.expiresAt
        )
        return .created(.init(body: .json(.init(invitation))))
    }

    func revokeTeamInvitation(_ input: Operations.RevokeTeamInvitation.Input) async throws -> Operations.RevokeTeamInvitation.Output {
        let invitation = try await groupService.revokeInvitation(
            groupID: try input.path.groupId.requireId(), invitationID: try input.path.invitationId.requireId()
        )
        return .ok(.init(body: .json(.init(invitation))))
    }

    func listTeamInvitationCandidates(
        _ input: Operations.ListTeamInvitationCandidates.Input
    ) async throws -> Operations.ListTeamInvitationCandidates.Output {
        let candidates = try await directoryRequest {
            try await groupService.invitationCandidates(groupID: try input.path.groupId.requireId(), query: input.query.query)
        }
        let directory: Components.Schemas.TeamInvitationCandidates.DirectoryPayload? = switch candidates.directory {
        case .available: .available
        case .unavailable: .unavailable
        case .limited: .limited
        case nil: nil
        }
        return .ok(.init(body: .json(.init(
            people: candidates.people.map { .init(displayName: $0.displayName, identity: $0.identity, email: $0.email) },
            directory: directory
        ))))
    }

    func lookUpTeamInvitationIdentity(
        _ input: Operations.LookUpTeamInvitationIdentity.Input
    ) async throws -> Operations.LookUpTeamInvitationIdentity.Output {
        let result = try await directoryRequest {
            try await groupService.lookUpInvitationIdentity(groupID: try input.path.groupId.requireId(), identity: input.query.identity)
        }
        return .ok(.init(body: .json(.init(
            identity: result.identity,
            known: result.person != nil,
            person: result.person.map { .init(displayName: $0.displayName, identity: $0.identity, email: $0.email) }
        ))))
    }

    /// Answers the directory's failures as problems.
    private func directoryRequest<Value>(_ operation: () async throws -> Value) async throws -> Value {
        do {
            return try await operation()
        } catch DirectoryService.Failure.notConfigured {
            throw ServerError.notFound("The deployment has no directory")
        } catch DirectoryService.Failure.rateLimited {
            throw ServerError(status: .tooManyRequests, title: "Directory Rate Limited", detail: "Search the directory again in a minute")
        } catch DirectoryService.Failure.unavailable {
            throw ServerError(status: .serviceUnavailable, title: "Directory Unavailable", detail: "The directory did not answer")
        }
    }

    func getTeamInvitationPolicy(_ input: Operations.GetTeamInvitationPolicy.Input) async throws -> Operations.GetTeamInvitationPolicy.Output {
        try authorizationService.checkIsResearcher()
        let settings = groupService.invitationSettings
        return .ok(.init(body: .json(.init(
            identityKind: .init(settings.kind), allowedDomains: settings.allowedDomains, directory: groupService.directoryService.directory != nil
        ))))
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
