//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation


enum RecoveryJournalError: Error, Equatable {
    case invalidRecord
    case wrongBinding
    case conflictingBytes
    case missingReservation
    case incompleteHistory
    case historyChanged
    case historyLimitExceeded
    case storageUnavailable
    case writeUnconfirmed
}


struct RecoveryJournalBinding: Codable, Equatable, Sendable {
    let environmentID: UUID
    let datasetGeneration: UUID
    let writerEpoch: UInt64

    var prefix: String {
        "recovery-journal/\(environmentID.uuidString.lowercased())/\(datasetGeneration.uuidString.lowercased())/"
    }
}


struct RecoveryJournalScopes: Codable, Equatable, Sendable {
    let read: [RecoveryScopeID]
    let write: [RecoveryScopeID]

    init(read: [RecoveryScopeID], write: [RecoveryScopeID]) {
        self.read = read.sorted()
        self.write = write.sorted()
    }

    func validate(team: UUID) throws {
        guard read == read.sorted(), write == write.sorted(),
              Set(read).count == read.count, Set(write).count == write.count,
              Set(read).isDisjoint(with: write), write.contains(.team(team)),
              (read + write).allSatisfy({
                  switch $0 {
                  case .team(let owner), .study(let owner, _): return owner == team
                  default: return false
                  }
              }) else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


/// The principal reference is an opaque ID from the independently verified identity mapping.
/// The membership ID identifies the incarnation; its version must be advanced by every role change.
struct RecoveryMembershipOperation: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        case demoteAdministrator
        case remove
    }

    enum Role: String, Codable, Sendable {
        case admin
        case researcher
    }

    // The fixed result envelope fits in 4 KiB. Each revocation has at most three UUIDs, a
    // fixed enum, a 64-bit timestamp and JSON field names, all within 512 bytes including separators.
    static let maximumRevocations = (RecoveryJournalEncoding.maximumBytes - 4_096) / 512

    let action: Action
    let teamID: UUID
    let membershipID: UUID
    let principalID: UUID
    let predecessorRole: Role
    let predecessorVersion: UInt64
    let invitationIDs: [UUID]
    let grantIDs: [UUID]

    init(
        action: Action,
        teamID: UUID,
        membershipID: UUID,
        principalID: UUID,
        predecessorRole: Role,
        predecessorVersion: UInt64,
        invitationIDs: [UUID] = [],
        grantIDs: [UUID] = []
    ) {
        self.action = action
        self.teamID = teamID
        self.membershipID = membershipID
        self.principalID = principalID
        self.predecessorRole = predecessorRole
        self.predecessorVersion = predecessorVersion
        self.invitationIDs = invitationIDs.sorted { $0.uuidString < $1.uuidString }
        self.grantIDs = grantIDs.sorted { $0.uuidString < $1.uuidString }
    }

    func requireResultCapacity() throws {
        guard invitationIDs.count <= Self.maximumRevocations,
              grantIDs.count <= Self.maximumRevocations - invitationIDs.count else { throw RecoveryJournalError.invalidRecord }
    }

    func validate() throws {
        guard predecessorVersion > 0, action != .demoteAdministrator || (predecessorRole == .admin && grantIDs.isEmpty),
              invitationIDs == invitationIDs.sorted(by: { $0.uuidString < $1.uuidString }),
              grantIDs == grantIDs.sorted(by: { $0.uuidString < $1.uuidString }),
              Set(invitationIDs).count == invitationIDs.count, Set(grantIDs).count == grantIDs.count else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


struct RecoveryJournalReservation: Codable, Equatable, Sendable {
    let schemaVersion: UInt64
    let binding: RecoveryJournalBinding
    let sequence: UInt64
    let operationID: UUID
    let scopes: RecoveryJournalScopes
    let scopeDigest: Data
    let operation: RecoveryRestriction

    init(
        binding: RecoveryJournalBinding,
        sequence: UInt64,
        operationID: UUID,
        scopes: RecoveryJournalScopes,
        operation: RecoveryMembershipOperation
    ) throws {
        try self.init(binding: binding, sequence: sequence, operationID: operationID, scopes: scopes, operation: .membership(operation))
    }

    init(
        binding: RecoveryJournalBinding, sequence: UInt64, operationID: UUID, scopes: RecoveryJournalScopes, operation: RecoveryRestriction
    ) throws {
        self.schemaVersion = 1
        self.binding = binding
        self.sequence = sequence
        self.operationID = operationID
        self.scopes = scopes
        self.scopeDigest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(scopes))
        self.operation = operation
        try validate()
    }

    func validate() throws {
        guard schemaVersion == 1, binding.writerEpoch > 0, sequence > 0,
              scopeDigest == (try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(scopes))) else {
            throw RecoveryJournalError.invalidRecord
        }
        try operation.validate(scopes)
        if case .browserClose(let request) = operation {
            guard request.transfers.allSatisfy({ UInt64($0.mintEpoch) <= binding.writerEpoch }) else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }
}


// swiftlint:disable:next file_types_order
struct RecoveryJournalResult: Codable, Equatable, Sendable {
    enum Outcome: Codable, Equatable, Sendable {
        case rejected
        case unchanged
        case restricted(RecoveryMembershipEffect)
        case withdrawn(RecoveryWithdrawalEffect)
        case studyGrantRevoked(RecoveryStudyGrantEffect)
        case invitationCodeRetired(RecoveryInvitationCodeEffect)
        case delegationRevoked(RecoveryDelegationEffect)
        case artifactDiscarded(RecoveryArtifactDiscardEffect)
        case sourceRetired(RecoverySourceRetirementEffect)
        case providerDisconnected(RecoveryProviderDisconnectEffect)
        case browserClosed(RecoveryBrowserCloseEffect)
    }

    let schemaVersion: UInt64
    let binding: RecoveryJournalBinding
    let sequence: UInt64
    let operationID: UUID
    let reservationDigest: Data
    let outcome: Outcome

    init(reservation: RecoveryJournalReservation, outcome: Outcome) throws {
        self.schemaVersion = 1
        self.binding = reservation.binding
        self.sequence = reservation.sequence
        self.operationID = reservation.operationID
        self.reservationDigest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))
        self.outcome = outcome
        try validate(reservation: reservation)
    }

    func validate(reservation: RecoveryJournalReservation) throws {
        try validateEnvelope()
        try reservation.validate()
        guard binding == reservation.binding, sequence == reservation.sequence,
              operationID == reservation.operationID,
              reservationDigest == (try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))) else {
            throw RecoveryJournalError.invalidRecord
        }
        if case .restricted(let effect) = outcome {
            let member = try reservation.operation.membership
            try effect.validateTransition(operation: member)
            guard effect.grants.allSatisfy({
                reservation.scopes.write.contains(.study(team: member.teamID, study: $0.studyID))
            }) else { throw RecoveryJournalError.invalidRecord }
        }
        try validateStudyRestriction(reservation.operation)
        try validateAuthorityRestriction(reservation.operation)
    }

    private func validateAuthorityRestriction(_ operation: RecoveryRestriction) throws {
        if case .browserClosed = outcome {
            guard case .browserClose = operation else { throw RecoveryJournalError.invalidRecord }
        }
        if case .providerDisconnected(let effect) = outcome {
            guard case .providerDisconnect(let link) = operation,
                  effect.resultingGeneration == link.generation + 1, effect.auditID != link.linkAuditID else {
                throw RecoveryJournalError.invalidRecord
            }
        }
        if case .artifactDiscarded = outcome {
            guard case .artifactDiscard = operation else { throw RecoveryJournalError.invalidRecord }
        }
        if case .withdrawn(let effect) = outcome {
            guard case .withdrawal(let request) = operation,
                  effect.resultingVersion == request.predecessorVersion + 1,
                  effect.effectiveAtMicroseconds >= (request.adoptions.last?.acceptedAt ?? request.createdAtMicroseconds) else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }

    private func validateStudyRestriction(_ operation: RecoveryRestriction) throws {
        if case .studyGrantRevoked(let effect) = outcome {
            guard case .studyGrant(let request) = operation else { throw RecoveryJournalError.invalidRecord }
            try effect.validate(request)
        }
        if case .invitationCodeRetired(let effect) = outcome {
            guard case .invitationCode(let request) = operation else { throw RecoveryJournalError.invalidRecord }
            try effect.validate(request)
        }
        if case .delegationRevoked(let effect) = outcome {
            guard case .delegation(let request) = operation else { throw RecoveryJournalError.invalidRecord }
            try request.validate(effect)
        }
        if case .sourceRetired(let effect) = outcome {
            guard case .sourceRetirement(let request) = operation else { throw RecoveryJournalError.invalidRecord }
            try request.validate(effect)
        }
    }

    func requireEmptyOutcome() throws {
        guard outcome == .rejected || outcome == .unchanged else { throw RecoveryGateError.invalid }
    }

    func retiredArtifactID(in operation: RecoveryRestriction) -> UUID? {
        guard case .artifactDiscarded = outcome, case .artifactDiscard(let request) = operation else {
            return nil
        }
        return request.artifactID
    }

    func validateEnvelope() throws {
        guard schemaVersion == 1, sequence > 0, binding.writerEpoch > 0, reservationDigest.count == 32 else {
            throw RecoveryJournalError.invalidRecord
        }
        if case .withdrawn(let effect) = outcome { try effect.validate() }
        if case .artifactDiscarded(let effect) = outcome { try effect.validate() }
        if case .sourceRetired(let effect) = outcome { try effect.validate() }
        if case .providerDisconnected(let effect) = outcome { try effect.validate() }
        if case .browserClosed(let effect) = outcome { try effect.validate() }
        if case .studyGrantRevoked(let effect) = outcome { try effect.validate() }
        if case .invitationCodeRetired(let effect) = outcome { try effect.validate() }
        if case .delegationRevoked(let effect) = outcome { try effect.validate() }
        if case .restricted(let effect) = outcome {
            try effect.validate()
        }
    }
}


/// Sorted-key JSON with integer times, closed enum values and sorted scope/cascade arrays.
/// A re-encoding check rejects unknown fields, duplicate fields and other representations of the same value.
enum RecoveryJournalEncoding {
    static let maximumBytes = 4 * 1024 * 1024

    static func encode(_ record: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes: Data
        do {
            bytes = try encoder.encode(record)
        } catch {
            throw RecoveryJournalError.invalidRecord
        }
        guard bytes.count <= maximumBytes else { throw RecoveryJournalError.invalidRecord }
        return bytes
    }

    static func decode<Record: Codable>(_ type: Record.Type, from bytes: Data) throws -> Record {
        guard bytes.count <= maximumBytes else { throw RecoveryJournalError.invalidRecord }
        do {
            let record = try JSONDecoder().decode(type, from: bytes)
            guard try encode(record) == bytes else { throw RecoveryJournalError.invalidRecord }
            return record
        } catch {
            throw RecoveryJournalError.invalidRecord
        }
    }

    static func digest(_ bytes: Data) -> Data {
        Data(SHA256.hash(data: bytes))
    }
}


struct RecoveryMembershipEffect: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case researcher
        case removed
    }

    struct InvitationRevocation: Codable, Equatable, Sendable {
        let invitationID: UUID
        let effectiveAtMicroseconds: Int64
        let auditID: UUID
    }

    struct GrantRevocation: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case dataReader = "data-reader"
            case dataExporter = "data-exporter"
            case auditReader = "audit-reader"
            case studyEditor = "study-editor"
            case principalInvestigator = "principal-investigator"
        }

        let studyID: UUID
        let grantID: UUID
        let kind: Kind
        let effectiveAtMicroseconds: Int64
        let auditID: UUID
    }

    let state: State
    let resultingVersion: UInt64
    /// UTC microseconds since the Unix epoch, taken from the committed database state.
    let effectiveAtMicroseconds: Int64
    let auditID: UUID
    let invitations: [InvitationRevocation]
    let grants: [GrantRevocation]

    init(
        state: State,
        resultingVersion: UInt64,
        effectiveAtMicroseconds: Int64,
        auditID: UUID,
        invitations: [InvitationRevocation],
        grants: [GrantRevocation]
    ) {
        self.state = state
        self.resultingVersion = resultingVersion
        self.effectiveAtMicroseconds = effectiveAtMicroseconds
        self.auditID = auditID
        self.invitations = invitations.sorted { $0.invitationID.uuidString < $1.invitationID.uuidString }
        self.grants = grants.sorted { $0.grantID.uuidString < $1.grantID.uuidString }
    }

    func validateTransition(operation: RecoveryMembershipOperation) throws {
        guard resultingVersion > operation.predecessorVersion,
              resultingVersion - operation.predecessorVersion == 1,
              invitations.map(\.invitationID) == operation.invitationIDs,
              grants.map(\.grantID) == operation.grantIDs,
              state == (operation.action == .remove ? .removed : .researcher) else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func validate() throws {
        let invitationIDs = invitations.map(\.invitationID)
        let grantIDs = grants.map(\.grantID)
        let auditIDs = [auditID] + invitations.map(\.auditID) + grants.map(\.auditID)
        guard resultingVersion > 0, state == .removed || grants.isEmpty,
              invitationIDs == invitationIDs.sorted(by: { $0.uuidString < $1.uuidString }),
              grantIDs == grantIDs.sorted(by: { $0.uuidString < $1.uuidString }),
              Set(invitationIDs).count == invitations.count, Set(grantIDs).count == grants.count,
              Set(auditIDs).count == auditIDs.count else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}
