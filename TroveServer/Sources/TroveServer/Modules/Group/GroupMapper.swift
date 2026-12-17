//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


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
        case .auditReader: self = .auditReader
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
