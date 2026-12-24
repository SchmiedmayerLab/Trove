//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


enum DraftPermission: String, Codable, Sendable {
    case inspect
    case edit
    case validate
    case publish
}


enum DelegationPreset: String, Codable, Sendable {
    case inspectStudy
    case editStudyDraft

    var permissions: Set<DraftPermission> {
        switch self {
        case .inspectStudy: [.inspect]
        case .editStudyDraft: [.inspect, .edit, .validate]
        }
    }

    /// The preset's permissions in the fixed order the API reports them.
    var orderedPermissions: [DraftPermission] {
        [DraftPermission.inspect, .edit, .validate, .publish].filter(permissions.contains)
    }
}


struct GrantorAuthority: Sendable {
    struct GroupMembership: Decodable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case path
            case parentID = "parentId"
        }

        let path: String
        let parentID: UUID?
    }

    let issuer: String
    let subject: String
    let enabled: Bool
    let roles: [String]
    let groupMemberships: [GroupMembership]

    var groups: [String] { groupMemberships.map(\.path) }

    init(issuer: String, subject: String, enabled: Bool, roles: [String], groups: [String]) {
        self.init(issuer: issuer, subject: subject, enabled: enabled, roles: roles, groupMemberships: groups.map {
            GroupMembership(path: $0, parentID: nil)
        })
    }

    init(issuer: String, subject: String, enabled: Bool, roles: [String], groupMemberships: [GroupMembership]) {
        self.issuer = issuer
        self.subject = subject
        self.enabled = enabled
        self.roles = roles
        self.groupMemberships = groupMemberships
    }

    func hasLiveGroupRole(_ role: AuthContext.GroupRole, group: Group) -> Bool {
        hasLiveMembership("admin", group: group) || (role == .researcher && hasLiveMembership("researcher", group: group))
    }

    func isLivePrincipalInvestigator(group: Group) -> Bool {
        hasLiveMembership("principal-investigator", group: group)
    }

    private func hasLiveMembership(_ suffix: String, group: Group) -> Bool {
        guard let teamID = group.id, !group.name.isEmpty, !group.name.utf8.contains(UInt8(ascii: "/")) else {
            return false
        }
        let path = "/\(group.name)/\(suffix)"
        return groupMemberships.contains { $0.parentID == teamID && $0.path.utf8.elementsEqual(path.utf8) }
    }
}


/// An explicit injectable boundary, never a cache of previously granted authority.
struct GrantorAuthorityProvider: Sendable {
    static let unavailable = Self { _ in
        throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
    }

    let fetch: @Sendable (AuditActor) async throws -> GrantorAuthority
}


/// Valid only for one stage and `DelegationAuthority.freshness`; each later stage prepares new access.
struct DraftAccess: Sendable {
    let stage: DelegationAuthority.Stage
    let principal: DelegationAuthority.Principal
    let operation: DraftPermission
    let authority: GrantorAuthority?
    /// The verified request context; absent only for queued execution.
    let request: AuthContext?
    let applicationRevision: String?
    let preparedAt: Date
}
