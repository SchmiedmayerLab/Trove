// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit


struct RecoveryDelegationEffect: Codable, Equatable, Sendable {
    let effectiveAtMicroseconds: Int64
    let auditID: UUID

    func validate() throws {
        guard effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000 else { throw RecoveryJournalError.invalidRecord }
    }
}


/// One immutable delegation incarnation. The journal carries no identity-provider subject or credential.
struct RecoveryDelegationRevocation: Codable, Equatable, Sendable {
    let teamID: UUID
    let studyID: UUID
    let delegationID: UUID
    let membershipID: UUID
    let principalID: UUID
    let preset: DelegationPreset
    let clientBinding: Data
    let createdAtMicroseconds: Int64
    let expiresAtMicroseconds: Int64

    var scopes: RecoveryJournalScopes {
        .init(read: [.team(teamID)], write: [.study(team: teamID, study: studyID)])
    }

    static func clientBinding(_ clientID: String) -> Data {
        Data(SHA256.hash(data: Data("trove.delegation.client.v1:\(clientID)".utf8)))
    }

    static func capture(_ grant: DelegationGrant, principalID: UUID, on transaction: any Database) async throws -> Self {
        let times = try await DelegationRepository.times(grant.id, on: transaction)
        return .init(
            teamID: grant.groupID,
            studyID: grant.studyID,
            delegationID: grant.id,
            membershipID: grant.grantorMembershipID,
            principalID: principalID,
            preset: grant.preset,
            clientBinding: clientBinding(grant.clientID),
            createdAtMicroseconds: times.created,
            expiresAtMicroseconds: times.expires
        )
    }

    func validate() throws {
        guard clientBinding.count == 32, createdAtMicroseconds > 0, expiresAtMicroseconds > createdAtMicroseconds,
              expiresAtMicroseconds < 253_402_300_800_000_000,
              expiresAtMicroseconds - createdAtMicroseconds <= 86_400_000_000 else { throw RecoveryJournalError.invalidRecord }
    }

    func validate(_ effect: RecoveryDelegationEffect) throws {
        try effect.validate()
        guard effect.effectiveAtMicroseconds >= createdAtMicroseconds else { throw RecoveryJournalError.invalidRecord }
    }

    func auditVersion(_ effect: RecoveryDelegationEffect) -> String {
        DelegationRepository.revocationVersion(
            membership: membershipID, created: createdAtMicroseconds, expires: expiresAtMicroseconds, revoked: effect.effectiveAtMicroseconds
        )
    }

    func event(context: AuditEvent.Context, effect: RecoveryDelegationEffect) -> AuditEvent {
        .init(
            context: context,
            action: .delegationRevoked,
            scope: .study(studyID: studyID, groupID: teamID),
            target: .init(id: delegationID, version: auditVersion(effect))
        )
    }
}
