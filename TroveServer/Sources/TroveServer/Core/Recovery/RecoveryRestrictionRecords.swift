// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


struct RecoveryWithdrawal: Codable, Equatable, Sendable {
    struct Adoption: Codable, Equatable, Sendable {
        let consentID: UUID
        let publicationID: UUID
        let revision: Int
        let acceptedAt: Int64
    }

    let teamID: UUID
    let studyID: UUID
    let participantID: UUID
    let principalID: UUID
    let enrollmentID: UUID
    let createdAtMicroseconds: Int64
    let predecessorVersion: Int64
    let revision: Int
    let adoptions: [Adoption]

    var validHistory: Bool {
        guard revision > 0, adoptions.count <= ConsentCollectionTimeline.maximumAcceptances,
              predecessorVersion == Int64(adoptions.count) + 1,
              adoptions.last.map({ $0.revision == revision }) ?? true else { return false }
        var ids = Set<UUID>()
        var publications = Set<UUID>()
        var previousRevision = 0
        var previousTime = createdAtMicroseconds
        for adoption in adoptions {
            guard ids.insert(adoption.consentID).inserted, publications.insert(adoption.publicationID).inserted,
                  adoption.revision > previousRevision, adoption.acceptedAt >= previousTime else { return false }
            previousRevision = adoption.revision
            previousTime = adoption.acceptedAt
        }
        return true
    }

    var scopes: RecoveryJournalScopes {
        .init(
            read: [.team(teamID), .study(team: teamID, study: studyID)],
            write: [.enrollment(team: teamID, study: studyID, participant: participantID, enrollment: enrollmentID)]
        )
    }
}


struct RecoveryWithdrawalEffect: Codable, Equatable, Sendable {
    let resultingVersion: Int64
    let effectiveAtMicroseconds: Int64
    let auditID: UUID
    let taskClosureBase: Int64

    func validate() throws {
        guard resultingVersion > 1, effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000,
              (0...Int64.max / 2).contains(taskClosureBase) else { throw RecoveryJournalError.invalidRecord }
    }
}


/// Preserve the exact version-one membership encoding, including historical reservation digests.
enum RecoveryRestriction: Codable, Equatable, Sendable {
    case membership(RecoveryMembershipOperation)
    case withdrawal(RecoveryWithdrawal)

    var membership: RecoveryMembershipOperation {
        get throws {
            guard case .membership(let request) = self else { throw RecoveryJournalError.invalidRecord }
            return request
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let request = try? container.decode(RecoveryMembershipOperation.self) {
            self = .membership(request)
        } else {
            self = .withdrawal(try container.decode(RecoveryWithdrawal.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .membership(let request): try request.encode(to: encoder)
        case .withdrawal(let request): try request.encode(to: encoder)
        }
    }

    func requireResultCapacity() throws {
        if case .membership(let request) = self { try request.requireResultCapacity() }
    }

    func validate(_ scopes: RecoveryJournalScopes) throws {
        switch self {
        case .membership(let request):
            try request.validate()
            try scopes.validate(team: request.teamID)
        case .withdrawal(let request):
            guard request.predecessorVersion > 0, request.predecessorVersion < Int64.max,
                  request.validHistory,
                  request.createdAtMicroseconds > 0, scopes == request.scopes else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }
}
