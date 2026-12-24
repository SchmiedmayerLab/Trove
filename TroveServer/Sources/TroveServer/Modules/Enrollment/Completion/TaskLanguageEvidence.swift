// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import TroveAPIServer


/// Reads the immutable publication evidence. Missing evidence cannot authorize a language.
enum TaskLanguageEvidence {
    static let unapproved = ServerError.conflict("The administration language has no publication approval at the session start")

    static func approval(publication: PublishedStudy, component: UUID, digest: String, language: LanguageTag) throws -> UUID {
        let matches = publication.instruments.filter { $0.componentID == component }
        guard matches.count == 1, let instrument = matches.first, instrument.sha256 == digest else {
            throw ConsentCollectionTimeline.inconsistent
        }
        let approvals = instrument.administrationLanguages.filter { $0.language == language.rawValue }
        guard approvals.count == 1, let approval = approvals.first else {
            throw ServerError.conflict("The administration language has no publication approval")
        }
        return approval.approvalID
    }

    static func approval(
        publication: PublishedStudy,
        instrument: PublishedStudyService.TaskInstrument,
        language: LanguageTag,
        startedAt: Date,
        on database: any Database
    ) async throws -> UUID {
        let matches = publication.instruments.filter { $0.componentID == instrument.componentID }
        guard matches.count == 1, let published = matches.first,
              published.sha256 == instrument.sha256, published.language == instrument.baseLanguage else {
            throw ConsentCollectionTimeline.inconsistent
        }
        let approvals = published.administrationLanguages.filter { $0.language == language.rawValue }
        guard approvals.count == 1, let approval = approvals.first,
              language.rawValue == instrument.baseLanguage || published.translationLanguages.contains(language.rawValue),
              let stored = try await QuestionnaireLanguageApproval.find(approval.approvalID, on: database),
              stored.studyID == instrument.studyID, stored.componentID == instrument.componentID,
              stored.sha256 == instrument.sha256, stored.language == language.rawValue,
              stored.approvedAt == approval.approvedAt,
              stored.approvedByIssuer == approval.approvedBy.issuer, stored.approvedBySubject == approval.approvedBy.subject,
              TaskWindow(opensAt: stored.approvedAt, cutoffAt: stored.revokedAt).admits(startedAt) else {
            throw unapproved
        }
        return approval.approvalID
    }
}
