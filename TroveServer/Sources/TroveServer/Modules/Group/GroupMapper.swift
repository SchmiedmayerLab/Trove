//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


enum MembershipTag {
    static func make(_ id: UUID, version: Int64) -> String {
        "\"membership-\(id.uuidString.lowercased())-v\(version)\""
    }

    static func parse(_ value: String, membershipID: UUID) throws -> Int64 {
        guard let suffix = value.split(separator: "v").last, let version = Int64(suffix.dropLast()), version > 0,
              value == make(membershipID, version: version) else {
            throw ServerError.badRequest("If-Match must contain the state tag of this membership")
        }
        return version
    }
}


/// A strong tag of a study's principal investigator, its active grant and every earlier one.
struct PrincipalInvestigatorTag: Equatable, Sendable {
    let studyID: UUID
    let grantID: UUID?
    let digest: String

    var value: String {
        let holder = grantID?.uuidString.lowercased() ?? "vacant"
        return "\"pi:\(studyID.uuidString.lowercased()):\(holder):\(digest)\""
    }

    private static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func parse(_ value: String, studyID: UUID) throws -> Self {
        let fields = value.dropFirst().dropLast().split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == "pi", UUID(uuidString: String(fields[1])) == studyID,
              validDigest(String(fields[3])) else { throw ServerError.badRequest("If-Match must contain the PI state tag of this study") }
        let grant = UUID(uuidString: String(fields[2]))
        guard fields[2] == "vacant" || grant != nil else { throw ServerError.badRequest("Invalid PI state tag") }
        let tag = Self(studyID: studyID, grantID: grant, digest: String(fields[3]))
        guard tag.value == value else { throw ServerError.badRequest("If-Match must contain one canonical PI state tag") }
        return tag
    }
}


extension Components.Schemas.GroupResponse {
    init(_ model: Group, role: AuthContext.GroupRole) throws {
        self.init(
            id: try model.requireId().uuidString,
            name: model.name,
            icon: model.icon,
            role: .init(role)
        )
    }
}


extension Components.Schemas.Team {
    init(_ model: Group) throws {
        self.init(id: try model.requireId().uuidString, name: model.name, icon: model.icon)
    }
}


extension Components.Schemas.TeamRole {
    init(_ role: AuthContext.GroupRole) {
        switch role {
        case .admin: self = .admin
        case .researcher: self = .researcher
        }
    }
}


extension AuthContext.GroupRole {
    init(_ role: Components.Schemas.TeamRole) {
        switch role {
        case .admin: self = .admin
        case .researcher: self = .researcher
        }
    }
}


extension AuthContext.StudyGrant {
    init(_ grant: Components.Schemas.StudyGrant) {
        switch grant {
        case .dataReader: self = .dataReader
        case .dataExporter: self = .dataExporter
        case .auditReader: self = .auditReader
        case .studyEditor: self = .studyEditor
        case .principalInvestigator: self = .principalInvestigator
        }
    }
}


extension Components.Schemas.TeamMember {
    init(_ record: TeamMemberRecord) {
        self.init(
            id: record.id.uuidString,
            groupId: record.groupID.uuidString,
            role: .init(record.role),
            stateTag: MembershipTag.make(record.id, version: record.version),
            person: .init(displayName: record.person.displayName, identity: record.person.identity, email: record.person.email),
            addedAt: record.addedAt,
            invitationId: record.invitationID?.uuidString,
            removedAt: record.removedAt
        )
    }
}


extension Components.Schemas.StudyAccessGrant {
    init(_ record: StudyAccessGrantRecord) {
        self.init(
            id: record.id.uuidString,
            studyId: record.studyID.uuidString,
            membershipId: record.membershipID.uuidString,
            kind: .init(record.kind),
            grantedAt: record.grantedAt,
            revokedAt: record.revokedAt
        )
    }
}


extension Components.Schemas.TeamIdentityKind {
    init(_ kind: TeamInvitationSettings.Kind) {
        switch kind {
        case .account: self = .account
        case .email: self = .email
        }
    }
}


extension Components.Schemas.TeamInvitation {
    init(_ record: TeamInvitationRecord) {
        let state: Components.Schemas.TeamInvitationState = switch record.state {
        case .pending: .pending
        case .accepted: .accepted
        case .revoked: .revoked
        case .expired: .expired
        }
        self.init(
            id: record.id.uuidString,
            groupId: record.groupID.uuidString,
            identityKind: .init(record.kind),
            identity: record.identity,
            role: .init(record.role),
            state: state,
            invitedBy: record.inviter.map { .init(displayName: $0.displayName, identity: $0.identity, email: $0.email) },
            createdAt: record.createdAt,
            expiresAt: record.expiresAt,
            revokedAt: record.revokedAt,
            acceptedAt: record.acceptedAt
        )
    }
}
