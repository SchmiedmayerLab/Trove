//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer
import Vapor


enum AuthEndpointRole: Sendable {
    case researcher(minRole: AuthContext.GroupRole, requiresGroupAccess: Bool)
    /// The study's audit record: the audit-reader or principal-investigator grant, or the administrator role in the
    /// study's team.
    case auditReader
    /// The study's collected data: the data-reader, data-exporter or principal-investigator grant.
    case dataReader
    /// Study exports and their downloads: the data-exporter or principal-investigator grant.
    case exporter
    case participant
    case authenticated
}


struct AuthEndpoint: Sendable {
    let method: HTTPMethod
    let path: String
    let body: Data?
    let contentType: HTTPMediaType?
    let role: AuthEndpointRole
    let successStatus: HTTPStatus
    var ifMatch: String?

    var isParticipant: Bool {
        if case .participant = role {
            return true
        }
        return false
    }

    var requiresAuthenticationOnly: Bool {
        if case .authenticated = role {
            return true
        }
        return false
    }

    var requiresGroupAccess: Bool {
        switch role {
        case .researcher(_, let required): required
        case .auditReader, .dataReader, .exporter: true
        case .participant, .authenticated: false
        }
    }

    var minRole: AuthContext.GroupRole {
        switch role {
        case .researcher(let role, _): role
        case .auditReader: .admin
        case .participant, .dataReader, .exporter, .authenticated: .researcher
        }
    }

    var requiresAuditReader: Bool {
        if case .auditReader = role {
            return true
        }
        return false
    }

    var requiresDataReader: Bool {
        if case .dataReader = role {
            return true
        }
        return false
    }

    var requiresExporter: Bool {
        if case .exporter = role {
            return true
        }
        return false
    }

    func with(ifMatch: String) -> Self {
        var endpoint = self
        endpoint.ifMatch = ifMatch
        return endpoint
    }
}
