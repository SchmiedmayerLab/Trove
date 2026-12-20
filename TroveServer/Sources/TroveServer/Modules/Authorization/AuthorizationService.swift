//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove


/// Centralized authorization. Every guard the application performs lives here so
/// permission rules can be audited in one place.
///
/// Naming convention:
/// - `checkIs<Role>` for the population of the caller (researcher, participant).
/// - `check<Role>Has<Resource>Access` for resource-aware checks. Role identifies the
///   actor; resource identifies what is being accessed.
/// - All guards throw on failure. When a guard fetches a resource as part of the
///   check, that resource is returned so callers do not have to fetch it again.
final class AuthorizationService: Module, @unchecked Sendable {
    @Dependency(ProfileRepository.self) var profileRepository
    @Dependency(EnrollmentRepository.self) var enrollmentRepository
    @Dependency(StudyRepository.self) var studyRepository
    @Dependency(GroupRepository.self) var groupRepository
    let platformAuthority: GrantorAuthorityProvider
    let grantorAuthority: GrantorAuthorityProvider
    /// The realm role of platform administrators, for teams and inference. Nil when none is configured, so that nobody
    /// is a platform administrator; the server does not start without one.
    let platformAdminRole: String?

    init(
        grantorAuthority: GrantorAuthorityProvider = .unavailable,
        platformAuthority: GrantorAuthorityProvider = .unavailable,
        platformAdminRole: String? = nil
    ) {
        self.platformAuthority = platformAuthority
        self.grantorAuthority = grantorAuthority
        self.platformAdminRole = platformAdminRole
    }

    @discardableResult
    func checkIsResearcher() throws -> AuthContext {
        try AuthContext.checkIsResearcher()
    }

    @discardableResult
    func checkIsParticipant() throws -> AuthContext {
        try AuthContext.checkIsParticipant()
    }

    /// Requires the stored role of the caller's active membership in the team to be at least `role`.
    @discardableResult
    func checkResearcherHasGroupAccess(_ groupId: UUID, role: AuthContext.GroupRole) async throws -> Group {
        let actor = try AuthContext.checkIsResearcher().auditContext.actor
        guard let group = try await groupRepository.find(id: groupId) else {
            throw ServerError.notFound(resource: "Group", identifier: groupId.uuidString)
        }
        try await requireTeamRole(role, in: groupId, of: actor, on: groupRepository.database)
        return group
    }

    /// Requires the researcher's active membership in the team, read on `database`, to hold at least `role`. An effect
    /// passes its own transaction, so that a removal or role change that committed first is seen.
    func requireTeamRole(_ role: AuthContext.GroupRole, in groupId: UUID, of actor: AuditActor, on database: any Database) async throws {
        guard let memberRole = try await TeamAuthority.role(of: actor, in: groupId, on: database), memberRole >= role else {
            throw ServerError.forbidden
        }
    }

    @discardableResult
    func checkResearcherHasStudyAccess(_ studyId: UUID, role: AuthContext.GroupRole) async throws -> Study {
        try AuthContext.checkIsResearcher()

        guard let study = try await studyRepository.find(id: studyId) else {
            throw ServerError.notFound(resource: "Study", identifier: studyId.uuidString)
        }
        // Authorize the group belonging to this exact study snapshot, not a group
        // from an earlier lookup followed by a second potentially changed study.
        try await checkResearcherHasGroupAccess(study.$group.id, role: role)
        try await RecoveryStudyGrantRestriction.requireAvailable(studyId, on: studyRepository.database)
        return study
    }

    /// Reading a study's audit record requires its audit-reader or principal-investigator grant, or the administrator role
    /// in the study's team.
    func checkResearcherHasStudyAuditAccess(_ studyId: UUID) async throws -> Study {
        let actor = try AuthContext.checkIsResearcher().auditContext.actor
        guard let study = try await studyRepository.find(id: studyId) else {
            throw ServerError.notFound(resource: "Study", identifier: studyId.uuidString)
        }
        try await requireStudyAuditAccess(study, of: actor, on: studyRepository.database)
        return study
    }

    /// Requires the researcher's administrator role in the study's team, or an audit-reader or principal-investigator grant
    /// on the study, read on `database`.
    func requireStudyAuditAccess(_ study: Study, of actor: AuditActor, on database: any Database) async throws {
        try await RecoveryStudyGrantRestriction.requireAvailable(study.requireID(), on: database)
        if try await TeamAuthority.role(of: actor, in: study.$group.id, on: database) == .admin {
            return
        }
        guard try await TeamAuthority.holdsStudyGrant(of: actor, among: AuthContext.StudyGrant.auditRecord, study: study, on: database) else {
            throw ServerError.forbidden
        }
    }

    /// Editing the study definition, publishing it and managing its invitation codes requires its study-editor or
    /// principal-investigator grant, or the administrator role in the study's team.
    @discardableResult
    func checkResearcherHasStudyEditAccess(_ studyId: UUID) async throws -> Study {
        let actor = try AuthContext.checkIsResearcher().auditContext.actor
        guard let study = try await studyRepository.find(id: studyId) else {
            throw ServerError.notFound(resource: "Study", identifier: studyId.uuidString)
        }
        try await Self.requireStudyEditAccess(study, of: actor, on: studyRepository.database)
        return study
    }

    /// Verifies the caller owns the enrollment with the given id. Returns the enrollment.
    func checkParticipantHasEnrollmentAccess(id enrollmentId: UUID) async throws -> Enrollment {
        let participantId = try await currentParticipantId()

        guard let enrollment = try await enrollmentRepository.find(id: enrollmentId) else {
            throw ServerError.notFound(resource: "Enrollment", identifier: enrollmentId.uuidString)
        }

        guard enrollment.$participant.id == participantId else {
            throw ServerError.notFound(resource: "Enrollment", identifier: enrollmentId.uuidString)
        }

        return enrollment
    }

    /// Verifies the caller has an enrollment in the given study. Returns the enrollment.
    func checkParticipantHasEnrollmentAccess(studyId: UUID) async throws -> Enrollment {
        let participantId = try await currentParticipantId()

        guard let enrollment = try await enrollmentRepository.find(participantId: participantId, studyId: studyId) else {
            throw ServerError.notFound(resource: "Enrollment", identifier: studyId.uuidString)
        }

        return enrollment
    }

    func currentParticipantId() async throws -> UUID {
        let context = try AuthContext.checkIsParticipant()
        guard let participant = try await profileRepository.findByIdentity(issuer: context.issuer, subject: context.subject) else {
            throw ServerError.notFound(resource: "Participant", identifier: context.subject)
        }
        return try participant.requireId()
    }
}


extension AuthorizationService {
    /// Requires the researcher's administrator role in the study's team, or a study-editor or principal-investigator
    /// grant on the study, read on `database`. An effect passes its own transaction.
    static func requireStudyEditAccess(_ study: Study, of actor: AuditActor, on database: any Database) async throws {
        try await RecoveryStudyGrantRestriction.requireAvailable(study.requireID(), on: database)
        try await requireStudyEditAuthority(study, of: actor, on: database)
    }

    /// The native editing authority. Effects establish the scope fence and hold the team lock before using it.
    static func requireStudyEditAuthority(_ study: Study, of actor: AuditActor, on database: any Database) async throws {
        if try await TeamAuthority.role(of: actor, in: study.$group.id, on: database) == .admin {
            return
        }
        let grants = try await TeamAuthority.studyGrants(of: actor, study: study, on: database)
        guard !grants.isDisjoint(with: AuthContext.StudyGrant.studyEditing) else {
            throw ServerError.forbidden
        }
    }
}
