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


/// A live projection of one page of study enrollments. It reads only this study's grants, omissions and assignments.
struct StudyParticipantStatusProjection {
    typealias Item = Components.Schemas.StudyParticipantStatus

    static let pageSizes = 1...25

    let database: any Database
    let sql: any SQLDatabase
    let studyID: UUID

    /// Share-locks the page's enrollments in ID order so withdrawal cannot interleave with the projection.
    func lockPage(after: UUID?, limit: Int) async throws -> (enrollments: [Enrollment], hasMore: Bool) {
        guard Self.pageSizes.contains(limit) else { throw ServerError.badRequest("Invalid participant status page size") }
        let scope: SQLQueryString = "FROM enrollments WHERE study_id = \(bind: studyID)"
        var position: SQLQueryString = ""
        if let after {
            guard try await !sql.raw("SELECT id \(scope) AND id = \(bind: after)").all().isEmpty else {
                throw ServerError.badRequest("Invalid participant status cursor")
            }
            position = "AND id > \(bind: after)"
        }
        let rows = try await sql.raw("SELECT id \(scope) \(position) ORDER BY id LIMIT \(bind: limit + 1)").all()
        let consents = ConsentRepository(database: database)
        var enrollments: [Enrollment] = []
        for row in rows.prefix(limit) {
            let enrollment = try await consents.enrollmentForDisclosure(id: row.decode(column: "id", as: UUID.self), on: database)
            guard enrollment.$study.id == studyID else { throw ServerError.forbidden }
            enrollments.append(enrollment)
        }
        return (enrollments, rows.count > limit)
    }

    func page(enrollments: [Enrollment], hasMore: Bool, now: Date) async throws -> Components.Schemas.StudyParticipantStatusPage {
        let latest = try await PublishedStudy.query(on: database).filter(\.$study.$id == studyID).max(\.$revision)
        let lifecycle = try await StudyLifecycle.current(studyID: studyID, on: database)
        let pauses = try await StudyLifecycle.pauses(of: lifecycle, on: database)
        let tasks = StatusTaskLifecycle(collectionClosedAt: lifecycle.dataCollectionClosedAt, pauses: pauses)
        var items: [Item] = []
        for enrollment in enrollments {
            try Task.checkCancellation()
            guard let latest, enrollment.currentRevision <= latest else { throw ConsentCollectionTimeline.inconsistent }
            items.append(try await item(enrollment, latest: latest, lifecycle: tasks, now: now))
        }
        return .init(
            studyId: studyID.uuidString.lowercased(),
            computedAt: now,
            items: items,
            nextAfter: hasMore ? items.last?.enrollmentId : nil
        )
    }

    private func item(_ enrollment: Enrollment, latest: Int, lifecycle: StatusTaskLifecycle, now: Date) async throws -> Item {
        let id = try enrollment.requireID()
        let ended = enrollment.endsAt.map { $0 <= now } ?? false
        var item = Item(
            enrollmentId: id.uuidString.lowercased(),
            currentRevision: enrollment.currentRevision,
            latestPublishedRevision: latest,
            state: ended ? .ended : .awaitingConsent
        )
        guard enrollment.withdrawnAt == nil else {
            item.state = .withdrawn
            return item
        }
        let timeline = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: now)
        guard let adoption = timeline.last else {
            return item
        }
        let acceptance = adoption.acceptance
        guard let publication = try await PublishedStudy.find(acceptance.publicationID, on: database),
              publication.$study.id == studyID, publication.revision == enrollment.currentRevision else {
            throw ConsentCollectionTimeline.inconsistent
        }
        item.state = ended ? .ended : .active
        item.consent = .init(
            consentId: acceptance.consentID.uuidString.lowercased(),
            publicationId: acceptance.publicationID.uuidString.lowercased(),
            acceptedAt: acceptance.acceptedAt
        )
        item.tasks = try await taskStatus(enrollment: enrollment, timeline: timeline, lifecycle: lifecycle, now: now)
        item.collection = try await collectionStatus(
            enrollment: enrollment, adoption: adoption, publication: publication, collectionClosedAt: lifecycle.collectionClosedAt, now: now
        )
        return item
    }
}


extension Controller {
    func getStudyParticipantStatus(_ input: Operations.GetStudyParticipantStatus.Input) async throws
        -> Operations.GetStudyParticipantStatus.Output {
        let page = try await studyService.participantStatusPage(
            studyID: input.path.studyId.requireId(),
            after: input.query.after?.requireId(),
            limit: input.query.limit ?? 10
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(page)))
    }
}


extension StudyService {
    func participantStatusPage(studyID: UUID, after: UUID?, limit: Int) async throws -> Components.Schemas.StudyParticipantStatusPage {
        let actor = try AuthContext.checkIsResearcher()
        _ = try await authorizationService.checkResearcherHasStudyDataAccess(studyID, actor: actor, on: repository.database)
        guard StudyParticipantStatusProjection.pageSizes.contains(limit) else {
            throw ServerError.badRequest("Invalid participant status page size")
        }
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        return try await TaskClock.transaction(on: repository.database) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let projection = StudyParticipantStatusProjection(database: transaction, sql: sql, studyID: studyID)
            // Task admission locks the enrollment before the study. Recheck study access in that same order.
            let owners = try await projection.lockPage(after: after, limit: limit)
            let study = try await self.repository.studyForDisclosure(id: studyID, on: transaction)
            try await self.authorizationService.checkResearcherHasStudyDataAccess(study, actor: actor, on: transaction)
            // Read times are compared with this one, and the database keeps microseconds.
            let now = try TaskOccurrenceStore.microseconds(TaskClock.now())
            let page = try await projection.page(enrollments: owners.enrollments, hasMore: owners.hasMore, now: now)
            try Task.checkCancellation()
            try await AuditRepository.recordDisclosureIntent(.init(
                context: actor.auditContext,
                action: .studyDataDisclosure,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: studyID)
            ), on: transaction)
            return page
        }
    }
}
