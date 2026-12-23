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
        /// Inspects the data collected in the study.
        case dataReader = "data-reader"
        /// Inspects, downloads and exports the data collected in the study.
        case dataExporter = "data-exporter"
        /// Reads the study's audit record.
        case auditReader = "audit-reader"
        /// Edits and publishes the study definition, manages its invitation codes and excuses participants from tasks.
        case studyEditor = "study-editor"
        /// The study's principal investigator: inspects, downloads and exports its data, reads its audit record, edits and
        /// publishes the study like a study editor and grants the other kinds within the study.
        case principalInvestigator = "principal-investigator"

        /// Each of these grants lets a researcher inspect the study's collected data.
        static let dataInspection: Set<Self> = [.dataReader, .dataExporter, .principalInvestigator]
        /// Each of these grants lets a researcher download and export the study's collected data.
        static let dataExport: Set<Self> = [.dataExporter, .principalInvestigator]
        /// Each of these grants lets a researcher read the study's audit record. Administrators of the study's team read it
        /// without a grant.
        static let auditRecord: Set<Self> = [.auditReader, .principalInvestigator]
        /// Each of these grants lets a researcher edit and publish the study definition, manage its invitation codes and
        /// excuse participants from tasks. Administrators of the study's team edit and publish the study definition and
        /// manage its invitation codes without a grant.
        static let studyEditing: Set<Self> = [.studyEditor, .principalInvestigator]
    }

    /// What a researcher realm token says about the person, for team invitations and the people they complete.
    struct PersonClaims: Sendable {
        /// The value of the configured account name claim, when the deployment configures one.
        var accountName: String?
        var emailVerified = false
        var displayName: String?
    }

    @TaskLocal static var current: AuthContext?

    let issuer: String
    let subject: String
    let email: String
    /// Realm roles of the token that its realm honors.
    let roles: [String]
    /// The realm that issued the token. Researchers sign in to the researcher realm only.
    let realm: KeycloakRealm
    let participantRole: String
    let executingClientID: String?
    let clientAccess: KeycloakClientPolicy.Access
    let delegationID: UUID?
    let tokenExpiresAt: Date?
    let sessionID: String?
    /// Capture once at the trusted boundary and carry explicitly across database callbacks.
    let auditContext: AuditEvent.Context
    /// Whether the researcher had an active Trove membership when the request began. It lets a request without one be
    /// refused before its body is read; every access check reads the stored membership itself.
    let isTeamMember: Bool
    /// Claims of a researcher realm token about the person; empty for other tokens.
    let person: PersonClaims

    /// An interactive session of a researcher realm account. Its stored team roles and study grants decide what it may
    /// access.
    var isResearcher: Bool {
        clientAccess == .interactive && realm == .researcher
    }

    init(
        issuer: String,
        subject: String,
        email: String,
        roles: [String],
        realm: KeycloakRealm,
        participantRole: String,
        isTeamMember: Bool = false,
        auditConfiguration: AuditConfiguration? = nil,
        executingClientID: String? = nil,
        clientAccess: KeycloakClientPolicy.Access = .interactive,
        delegationID: UUID? = nil,
        tokenExpiresAt: Date? = nil,
        sessionID: String? = nil,
        person: PersonClaims = .init(),
        correlationID: UUID = UUID()
    ) {
        self.issuer = issuer
        self.subject = subject
        self.email = email
        self.roles = roles
        self.realm = realm
        self.participantRole = participantRole
        self.isTeamMember = realm == .researcher && isTeamMember
        self.executingClientID = executingClientID
        self.clientAccess = clientAccess
        self.delegationID = delegationID
        self.tokenExpiresAt = tokenExpiresAt
        self.sessionID = sessionID
        self.person = realm == .researcher ? person : .init()
        self.auditContext = .init(
            actor: .init(issuer: issuer, subject: subject),
            executingClientID: executingClientID,
            delegationID: delegationID,
            correlationID: correlationID,
            applicationRevision: auditConfiguration?.applicationRevision
        )
    }

    @discardableResult
    static func checkIsResearcher() throws -> AuthContext {
        let context = try requireCurrent()
        guard context.isResearcher else {
            throw ServerError.forbidden
        }
        return context
    }

    @discardableResult
    static func checkIsParticipant() throws -> AuthContext {
        let context = try requireCurrent()
        guard context.clientAccess == .interactive, context.realm == .participant, context.roles.contains(context.participantRole) else {
            throw ServerError.forbidden
        }
        return context
    }

    static func requireCurrent() throws -> AuthContext {
        guard let context = current else {
            throw ServerError.missingToken
        }
        return context
    }
}
