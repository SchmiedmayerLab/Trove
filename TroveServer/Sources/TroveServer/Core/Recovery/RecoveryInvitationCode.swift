// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


struct RecoveryInvitationCodeEffect: Codable, Equatable, Sendable {
    let effectiveAtMicroseconds: Int64
    let auditID: UUID
    let endsAtMicroseconds: Int64?

    func validate() throws {
        guard effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000,
              endsAtMicroseconds.map({ $0 > effectiveAtMicroseconds && $0 < 253_402_300_800_000_000 }) ?? true else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func validate(_ request: RecoveryInvitationCode) throws {
        try validate()
        guard effectiveAtMicroseconds >= request.createdAtMicroseconds,
              request.redemption != nil || endsAtMicroseconds == nil else { throw RecoveryJournalError.invalidRecord }
    }
}


/// A code is a bearer credential. Only its opaque incarnation and the admission identity enter the journal.
struct RecoveryInvitationCode: Codable, Equatable, Sendable {
    struct Redemption: Codable, Equatable, Sendable {
        let participantID: UUID
        let enrollmentID: UUID
        let publicationID: UUID
        let revision: Int
    }

    let teamID: UUID
    let studyID: UUID
    let codeID: UUID
    let createdAtMicroseconds: Int64
    let principalID: UUID?
    let redemption: Redemption?

    var scopes: RecoveryJournalScopes {
        .init(read: [.team(teamID)], write: [.study(team: teamID, study: studyID)])
    }

    var action: AuditEvent.Action { redemption == nil ? .invitationCodeDeleted : .invitationCodeRedeemed }

    var auditVersion: String { "\(createdAtMicroseconds):\(redemption?.enrollmentID.uuidString.lowercased() ?? "deleted")" }

    func validate(journal: Bool) throws {
        guard createdAtMicroseconds > 0, createdAtMicroseconds < 253_402_300_800_000_000,
              !journal || principalID != nil,
              redemption.map({ $0.revision > 0 && $0.revision <= PublishedStudy.maximumRevision }) ?? true else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func event(context: AuditEvent.Context) -> AuditEvent {
        .init(
            context: context,
            action: action,
            scope: .study(studyID: studyID, groupID: teamID),
            target: .init(id: codeID, version: auditVersion)
        )
    }
}
