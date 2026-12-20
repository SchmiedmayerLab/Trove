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

    func validate() throws {
        guard predecessorVersion > 0, predecessorVersion < Int64.max, validHistory, createdAtMicroseconds > 0 else {
            throw RecoveryJournalError.invalidRecord
        }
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


/// A grant has one immutable incarnation and a one-way active-to-revoked transition.
struct RecoveryStudyGrantRestriction: Codable, Equatable, Sendable {
    let teamID: UUID
    let studyID: UUID
    let grantID: UUID
    let membershipID: UUID
    let principalID: UUID
    let kind: RecoveryMembershipEffect.GrantRevocation.Kind
    let grantedAtMicroseconds: Int64
    let replacementMembershipID: UUID?
    let predecessorStateDigest: String?

    var scopes: RecoveryJournalScopes {
        .init(read: [.team(teamID)], write: [.study(team: teamID, study: studyID)])
    }

    func validate() throws {
        guard grantedAtMicroseconds > 0, grantedAtMicroseconds < 253_402_300_800_000_000,
              (replacementMembershipID == nil) == (predecessorStateDigest == nil),
              predecessorStateDigest.map(PrincipalInvestigatorTag.validDigest) ?? true,
              replacementMembershipID == nil || (kind == .principalInvestigator && replacementMembershipID != membershipID) else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


struct RecoveryStudyGrantEffect: Codable, Equatable, Sendable {
    struct Replacement: Codable, Equatable, Sendable {
        let grantID: UUID
        let principalID: UUID
        let grantedAtMicroseconds: Int64
        let auditID: UUID
    }

    let effectiveAtMicroseconds: Int64
    let auditID: UUID
    // A receipt for the live API retry. Replay never creates the replacement.
    let replacement: Replacement?

    func validate() throws {
        guard effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000,
              replacement.map({
                  $0.grantedAtMicroseconds >= effectiveAtMicroseconds && $0.grantedAtMicroseconds < 253_402_300_800_000_000
                      && $0.auditID != auditID
              }) ?? true else { throw RecoveryJournalError.invalidRecord }
    }

    func validate(_ request: RecoveryStudyGrantRestriction) throws {
        try validate()
        guard effectiveAtMicroseconds >= request.grantedAtMicroseconds,
              (replacement != nil) == (request.replacementMembershipID != nil),
              replacement.map({ $0.grantID != request.grantID }) ?? true else { throw RecoveryJournalError.invalidRecord }
    }
}


/// Preserve the exact version-one membership encoding, including historical reservation digests.
enum RecoveryRestriction: Codable, Equatable, Sendable {
    case membership(RecoveryMembershipOperation)
    case withdrawal(RecoveryWithdrawal)
    case studyGrant(RecoveryStudyGrantRestriction)
    case invitationCode(RecoveryInvitationCode)
    case delegation(RecoveryDelegationRevocation)
    case artifactDiscard(RecoveryArtifactDiscard)
    case sourceRetirement(RecoverySourceRetirement)
    case providerDisconnect(RecoveryProviderLink)
    case browserClose(RecoveryBrowserClose)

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
        } else if let request = try? container.decode(RecoveryWithdrawal.self) {
            self = .withdrawal(request)
        } else if let request = try? container.decode(RecoveryStudyGrantRestriction.self) {
            self = .studyGrant(request)
        } else if let request = try? container.decode(RecoveryInvitationCode.self) {
            self = .invitationCode(request)
        } else if let request = try? container.decode(RecoveryDelegationRevocation.self) {
            self = .delegation(request)
        } else if let request = try? container.decode(RecoveryArtifactDiscard.self) {
            self = .artifactDiscard(request)
        } else if let request = try? container.decode(RecoveryProviderLink.self) {
            self = .providerDisconnect(request)
        } else if let request = try? container.decode(RecoveryBrowserClose.self) {
            self = .browserClose(request)
        } else {
            self = .sourceRetirement(try container.decode(RecoverySourceRetirement.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .membership(let request): try request.encode(to: encoder)
        case .withdrawal(let request): try request.encode(to: encoder)
        case .studyGrant(let request): try request.encode(to: encoder)
        case .invitationCode(let request): try request.encode(to: encoder)
        case .delegation(let request): try request.encode(to: encoder)
        case .artifactDiscard(let request): try request.encode(to: encoder)
        case .sourceRetirement(let request): try request.encode(to: encoder)
        case .providerDisconnect(let request): try request.encode(to: encoder)
        case .browserClose(let request): try request.encode(to: encoder)
        }
    }

    func requireResultCapacity() throws {
        if case .membership(let request) = self { try request.requireResultCapacity() }
    }

    func validate(_ scopes: RecoveryJournalScopes) throws {
        let expected: RecoveryJournalScopes
        switch self {
        case .membership(let request):
            try request.validate()
            try scopes.validate(team: request.teamID)
            return
        case .studyGrant(let request):
            try request.validate()
            expected = request.scopes
        case .invitationCode(let request):
            try request.validate(journal: true)
            expected = request.scopes
        case .delegation(let request):
            try request.validate()
            expected = request.scopes
        case .artifactDiscard(let request):
            try request.validate()
            expected = request.scopes
        case .sourceRetirement(let request):
            try request.validate()
            expected = request.scopes
        case .browserClose(let request):
            try request.validate()
            expected = request.scopes
        case .providerDisconnect(let request):
            try request.validate()
            expected = request.scopes
        case .withdrawal(let request):
            try request.validate()
            expected = request.scopes
        }
        guard scopes == expected else { throw RecoveryJournalError.invalidRecord }
    }
}
