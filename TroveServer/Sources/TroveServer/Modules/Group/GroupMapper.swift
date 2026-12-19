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
