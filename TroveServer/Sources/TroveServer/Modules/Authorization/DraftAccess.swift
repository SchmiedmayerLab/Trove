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


/// The current state of a researcher realm account, read from the identity service.
/// Team roles and study grants are Trove's and are read from its database.
struct GrantorAuthority: Sendable {
    let issuer: String
    let subject: String
    let enabled: Bool
    /// Realm roles; read only where a check needs them, such as platform administration.
    let roles: [String]

    init(issuer: String, subject: String, enabled: Bool, roles: [String] = []) {
        self.issuer = issuer
        self.subject = subject
        self.enabled = enabled
        self.roles = roles
    }

    /// The account exists, is enabled and is the given identity.
    func isEnabledAccount(of actor: AuditActor) -> Bool {
        enabled && issuer.utf8.elementsEqual(actor.issuer.utf8) && subject.utf8.elementsEqual(actor.subject.utf8)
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
