//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


extension Controller {
    func getStudiesStudyIdAuditEvents(
        _ input: Operations.GetStudiesStudyIdAuditEvents.Input
    ) async throws -> Operations.GetStudiesStudyIdAuditEvents.Output {
        let page = try await studyService.auditPage(
            studyID: input.path.studyId.requireId(), before: input.query.before.map { try $0.requireId() }, limit: input.query.limit ?? 50
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(.init(
            studyId: page.studyID.uuidString, records: try page.records.map { try .init($0) }, nextBefore: page.nextBefore?.uuidString
        ))))
    }
}


extension Components.Schemas.StudyAuditRecord {
    init(_ record: StudyAuditRecord) throws {
        let outcome: OutcomePayload
        switch record.outcome {
        case .succeeded: outcome = .succeeded
        case .disclosureIntent: outcome = .disclosureIntent
        }
        try self.init(
            id: record.id.uuidString,
            occurredAt: record.occurredAt,
            actor: .init(issuer: record.actor.issuer, subject: record.actor.subject),
            initiator: record.initiator.map { .init(issuer: $0.issuer, subject: $0.subject) },
            executingClientId: record.executingClientID,
            delegationId: record.delegationID?.uuidString,
            action: .init(record.action),
            targetId: record.target.id.uuidString,
            targetVersion: record.target.version,
            outcome: outcome,
            correlationId: record.correlationID.uuidString,
            applicationRevision: record.applicationRevision
        )
    }
}


extension Components.Schemas.StudyAuditAction {
    init(_ action: AuditEvent.Action) throws {
        // Only the actions in the study audit contract are available through this route.
        guard let projected = Self(rawValue: action.rawValue) else { throw AuditError.invalidScope }
        self = projected
    }
}
