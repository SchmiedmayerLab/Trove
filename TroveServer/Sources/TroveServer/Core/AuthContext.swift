//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


struct AuthContext: Sendable {
    enum GroupRole: String, Sendable, Comparable {
        case researcher
        case admin

        private var level: Int {
            switch self {
            case .researcher: 0
            case .admin: 1
            }
        }

        static func < (lhs: GroupRole, rhs: GroupRole) -> Bool {
            lhs.level < rhs.level
        }
    }

    /// Access to one study in addition to the team role.
    enum StudyGrant: String, Sendable, CaseIterable {
        case dataReader = "data-reader"
        case auditReader = "audit-reader"
        case principalInvestigator = "principal-investigator"
    }

    @TaskLocal static var current: AuthContext?

    let issuer: String
    let subject: String
    let email: String
    let roles: [String]
    let researcherRole: String
    let participantRole: String
    let executingClientID: String?
    let clientAccess: KeycloakClientPolicy.Access
    let delegationID: UUID?
    let tokenExpiresAt: Date?
    let sessionID: String?
    /// Capture once at the trusted boundary and carry explicitly across database callbacks.
    let auditContext: AuditEvent.Context

    /// Original paths for authorization that requires byte-exact group identity.
    private let groupPaths: [String]

    /// Parsed JWT group paths (e.g., "/Schmiedmayer Lab/admin") as a membership map.
    let groupMemberships: [String: GroupRole]
    /// Independent governed-data capability; administration alone does not imply it.
    let auditReaderGroups: Set<String>
    /// Study export approval is separately granted and applies together with clinical data access.
    let principalInvestigatorGroups: Set<String>
    /// Clinical disclosure is separately granted; neither administration nor audit access implies it.
    let dataReaderGroups: Set<String>

    init(
        issuer: String,
        subject: String,
        email: String,
        roles: [String],
        groups: [String],
        researcherRole: String,
        participantRole: String,
        auditConfiguration: AuditConfiguration? = nil,
        executingClientID: String? = nil,
        clientAccess: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        tokenExpiresAt: Date? = nil,
        sessionID: String? = nil,
        correlationID: UUID = UUID()
    ) {
        self.issuer = issuer
        self.subject = subject
        self.email = email
        self.roles = roles
        self.groupPaths = groups
        self.researcherRole = researcherRole
        self.participantRole = participantRole
        self.executingClientID = executingClientID
        self.clientAccess = clientAccess
        self.delegationID = delegationID
        self.tokenExpiresAt = tokenExpiresAt
        self.sessionID = sessionID
        self.auditContext = .init(
            actor: .init(issuer: issuer, subject: subject),
            executingClientID: executingClientID,
            delegationID: delegationID,
            correlationID: correlationID,
            applicationRevision: auditConfiguration?.applicationRevision
        )

        var memberships: [String: GroupRole] = [:]
        var auditReaders: Set<String> = []
        var investigators: Set<String> = []
        var dataReaders: Set<String> = []
        for path in groups {
            guard path.hasPrefix("/") else { continue }
            // Empty segments are invalid claims, not alternate spellings of a group.
            let parts = path.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty else { continue }
            let groupName = String(parts[0])
            if parts[1] == "audit-reader" {
                auditReaders.insert(groupName)
                continue
            }
            if parts[1] == "principal-investigator" {
                investigators.insert(groupName)
                continue
            }
            if parts[1] == "data-reader" {
                dataReaders.insert(groupName)
                continue
            }
            guard let role = GroupRole(rawValue: String(parts[1])) else { continue }
            memberships[groupName] = max(memberships[groupName] ?? role, role)
        }
        self.groupMemberships = memberships
        self.auditReaderGroups = auditReaders
        self.principalInvestigatorGroups = investigators
        self.dataReaderGroups = dataReaders
    }

    @discardableResult
    static func checkIsResearcher() throws -> AuthContext {
        let context = try requireCurrent()
        guard context.clientAccess == .interactive, context.roles.contains(context.researcherRole) else {
            throw ServerError.forbidden
        }
        return context
    }

    @discardableResult
    static func checkIsParticipant() throws -> AuthContext {
        let context = try requireCurrent()
        guard context.clientAccess == .interactive, context.roles.contains(context.participantRole) else {
            throw ServerError.forbidden
        }
        return context
    }

    @discardableResult
    static func checkHasAccess(groupName: String, role: GroupRole) throws -> AuthContext {
        let context = try checkIsResearcher()
        guard let memberRole = context.groupMemberships[groupName], memberRole >= role else {
            throw ServerError.forbidden
        }
        return context
    }

    static func checkHasAuditAccess(groupName: String) throws {
        let context = try checkHasAccess(groupName: groupName, role: .admin)
        guard context.auditReaderGroups.contains(groupName) else { throw ServerError.forbidden }
    }

    static func checkHasDataAccess(groupName: String) throws {
        try requireCurrent().checkDataAccess(groupName: groupName)
    }

    static func requireCurrent() throws -> AuthContext {
        guard let context = current else {
            throw ServerError.missingToken
        }
        return context
    }

    func hasExactGroupRole(_ role: GroupRole, groupName: String) -> Bool {
        hasExactGroupPath(groupName: groupName, suffix: GroupRole.admin.rawValue)
            || (role == .researcher && hasExactGroupPath(groupName: groupName, suffix: role.rawValue))
    }

    func isExactPrincipalInvestigator(groupName: String) -> Bool {
        hasExactGroupPath(groupName: groupName, suffix: "principal-investigator")
    }

    private func hasExactGroupPath(groupName: String, suffix: String) -> Bool {
        guard !groupName.isEmpty, !groupName.utf8.contains(UInt8(ascii: "/")) else {
            return false
        }
        let expected = "/\(groupName)/\(suffix)"
        return groupPaths.contains { $0.utf8.elementsEqual(expected.utf8) }
    }

    /// Database callbacks use the captured verified actor, not request-local task storage.
    func checkExactDataAccess(groupName: String) throws {
        guard clientAccess == .interactive, roles.contains(researcherRole),
              hasExactGroupRole(.researcher, groupName: groupName),
              hasExactGroupPath(groupName: groupName, suffix: "data-reader") else {
            throw ServerError.forbidden
        }
    }

    /// The grants that the checks of this context honor on the studies of a team.
    /// Group paths of the token apply to every study of the team.
    func studyGrants(groupName: String) -> Set<StudyGrant> {
        guard let role = groupMemberships[groupName] else {
            return []
        }
        var grants: Set<StudyGrant> = []
        if dataReaderGroups.contains(groupName) { grants.insert(.dataReader) }
        if role == .admin, auditReaderGroups.contains(groupName) { grants.insert(.auditReader) }
        // Exports compare the principal investigator path by its exact bytes.
        if isExactPrincipalInvestigator(groupName: groupName) { grants.insert(.principalInvestigator) }
        return grants
    }

    func checkDataAccess(groupName: String) throws {
        guard clientAccess == .interactive, roles.contains(researcherRole),
              groupMemberships[groupName] != nil, dataReaderGroups.contains(groupName) else {
            throw ServerError.forbidden
        }
    }
}
