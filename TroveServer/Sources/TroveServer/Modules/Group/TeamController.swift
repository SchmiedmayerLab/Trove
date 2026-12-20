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
        let page = try await groupService.listPlatformTeams(after: input.query.afterGroupId, limit: input.query.limit ?? 50)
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

    func listTeamMembers(_ input: Operations.ListTeamMembers.Input) async throws -> Operations.ListTeamMembers.Output {
        let groupID = try input.path.groupId.requireId()
        let page = try await groupService.listMembers(groupID: groupID, after: input.query.after, limit: input.query.limit ?? 50)
        return .ok(.init(body: .json(.init(
            members: page.members.map(Components.Schemas.TeamMember.init), nextAfter: page.next?.uuidString
        ))))
    }

    func setTeamMemberRole(_ input: Operations.SetTeamMemberRole.Input) async throws -> Operations.SetTeamMemberRole.Output {
        let groupID = try input.path.groupId.requireId()
        let membershipID = try input.path.membershipId.requireId()
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let member = try await groupService.setMemberRole(
            groupID: groupID,
            membershipID: membershipID,
            role: .init(body.role),
            expectedVersion: MembershipTag.parse(input.headers.ifMatch, membershipID: membershipID)
        )
        return .ok(.init(body: .json(.init(member))))
    }

    func removeTeamMember(_ input: Operations.RemoveTeamMember.Input) async throws -> Operations.RemoveTeamMember.Output {
        let member = try await groupService.removeMember(
            groupID: try input.path.groupId.requireId(), membershipID: try input.path.membershipId.requireId()
        )
        return .ok(.init(body: .json(.init(member))))
    }

    func listStudyAccessGrants(_ input: Operations.ListStudyAccessGrants.Input) async throws -> Operations.ListStudyAccessGrants.Output {
        let access = try await groupService.listStudyAccess(studyID: try input.path.studyId.requireId())
        return .ok(.init(body: .json(.init(
            principalInvestigatorStateTag: access.tag.value, grants: access.grants.map(Components.Schemas.StudyAccessGrant.init)
        ))))
    }

    func grantStudyAccess(_ input: Operations.GrantStudyAccess.Input) async throws -> Operations.GrantStudyAccess.Output {
        let studyID = try input.path.studyId.requireId()
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let result = try await groupService.grantStudyAccess(
            studyID: studyID,
            membershipID: try body.membershipId.requireId(),
            kind: .init(body.kind),
            expectedPI: try input.headers.ifMatch.map { try PrincipalInvestigatorTag.parse($0, studyID: studyID) }
        )
        let grant = Components.Schemas.StudyAccessGrant(result.grant)
        return result.created ? .created(.init(body: .json(grant))) : .ok(.init(body: .json(grant)))
    }

    func revokeStudyAccess(_ input: Operations.RevokeStudyAccess.Input) async throws -> Operations.RevokeStudyAccess.Output {
        let grant = try await groupService.revokeStudyAccess(
            studyID: try input.path.studyId.requireId(), grantID: try input.path.accessGrantId.requireId()
        )
        return .ok(.init(body: .json(.init(grant))))
    }
}
