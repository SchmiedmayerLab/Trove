//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Fluent
import Foundation
import SQLKit
import TroveAPIServer
import Vapor


extension Controller {
    func observeAccountAttribute(
        _ input: Operations.ObserveAccountAttribute.Input
    ) async throws -> Operations.ObserveAccountAttribute.Output {
        _ = try AuthContext.checkIsParticipant()
        guard case .json(let observation) = input.body else { throw ServerError.invalidRequestBody }
        try await AccountAttributeStore.observe(
            observation,
            sourceID: input.path.sourceId.requireId(),
            proof: .init(registrationID: input.headers.troveSourceInstallationID, credentialBase64: input.headers.troveSourceCredential),
            settings: accountAttributeSettings,
            on: sourceBindingService.database
        )
        return .noContent(.init())
    }

    func getStudyAccountAttribute(
        _ input: Operations.GetStudyAccountAttribute.Input
    ) async throws -> Operations.GetStudyAccountAttribute.Output {
        let current = try await studyService.currentAccountAttribute(
            input.path.attribute,
            studyID: input.path.studyId.requireId(),
            enrollmentID: input.path.enrollmentId.requireId(),
            birthDateStudies: accountAttributeSettings.birthDateStudies
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(current)))
    }
}


extension StudyService {
    /// The accepted revision must grant the attribute; birth date also needs this deployment's study authorization.
    private static func permits(
        _ attribute: Components.Schemas.AccountAttribute, toggles: [String: Bool], studyID: UUID, birthDateStudies: Set<UUID>
    ) -> Bool {
        guard toggles["account-attribute-" + attribute.rawValue] == true else {
            return false
        }
        return attribute != .dateOfBirth || birthDateStudies.contains(studyID)
    }

    private static func checkAccountAttributeDataAccess(_ study: Study, actor: AuthContext, on database: any Database) async throws {
        guard let group = try await Group.find(study.$group.id, on: database) else {
            throw ServerError.notFound("Study group not found")
        }
        try actor.checkExactDataAccess(groupName: group.name)
    }

    /// Links one current value to the accepted consent before disclosure.
    func currentAccountAttribute(
        _ attribute: Components.Schemas.AccountAttribute, studyID: UUID, enrollmentID: UUID, birthDateStudies: Set<UUID>
    ) async throws -> Components.Schemas.AccountAttributeValue {
        let actor = try AuthContext.checkIsResearcher()
        let database = repository.database
        guard let study = try await Study.find(studyID, on: database) else {
            throw ServerError.notFound(resource: "Study", identifier: studyID.uuidString)
        }
        try await Self.checkAccountAttributeDataAccess(study, actor: actor, on: database)
        guard !database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let unavailable = ServerError.notFound("Account attribute unavailable")
            guard let owner = try await Enrollment.find(enrollmentID, on: transaction), owner.$study.id == studyID else { throw unavailable }
            let consents = ConsentRepository(database: transaction)
            let participantID = owner.$participant.id
            _ = try await consents.lockParticipant(id: participantID, on: transaction)
            let enrollment = try await consents.lockEnrollment(id: enrollmentID, on: transaction)
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            try await Self.checkAccountAttributeDataAccess(study, actor: actor, on: transaction)
            guard enrollment.$study.id == studyID, enrollment.$participant.id == participantID else { throw unavailable }
            // Follow the participant, enrollment and study locks with the owning lifecycle's disclosure fence.
            let lifecycle = try await StudyLifecycle.current(studyID: studyID, on: transaction, lock: .share, requireStored: true)
            let now = Date()
            guard lifecycle.collectsData, enrollment.withdrawnAt == nil,
                  enrollment.endsAt.map({ now < $0 }) ?? true else { throw unavailable }
            // Defers the read while the current consent lies ahead of this server's clock.
            _ = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: transaction, asOf: now)
            guard let consent = try await consents.findConsentRecord(enrollmentId: enrollmentID, revision: enrollment.currentRevision),
                  Self.permits(attribute, toggles: consent.userResponses.toggles, studyID: studyID, birthDateStudies: birthDateStudies),
                  let current = try await AccountAttributeStore.current(participantID: participantID, attribute: attribute, at: now, on: sql)
            else { throw unavailable }
            let receipt = UUID()
            let consentID = try consent.requireID()
            try await AuditRepository.recordDisclosureIntent(.init(
                context: actor.auditContext,
                action: .accountAttributeDisclosed,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: receipt)
            ), on: transaction)
            try await sql.raw("""
                INSERT INTO account_attribute_disclosures (receipt_id, participant_id, observation_id, consent_id, enrollment_id, study_id)
                VALUES (\(bind: receipt), \(bind: participantID), \(bind: current.observationID), \(bind: consentID),
                        \(bind: enrollmentID), \(bind: studyID))
                """)
                .run()
            return current.value
        }
    }
}
