// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


struct RecoverySourceRetirementEffect: Codable, Equatable, Sendable {
    let effectiveAtMicroseconds: Int64
    let auditID: UUID

    func validate() throws {
        guard effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000 else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


/// The native logical source and, optionally, one installation incarnation. No credential or verifier enters the journal.
struct RecoverySourceRetirement: Codable, Equatable, Sendable {
    struct Installation: Codable, Equatable, Sendable {
        let registrationID: UUID
        let createdAtMicroseconds: Int64
    }

    let participantID: UUID
    let principalID: UUID?
    let sourceID: UUID
    let repositoryKind: SourceRepositoryKind
    let keyID: UUID
    let keyEpoch: String
    let sourceCreatedAtMicroseconds: Int64
    let installation: Installation?

    var targetID: UUID { installation?.registrationID ?? sourceID }

    var scope: RecoveryScopeID {
        if let installation {
            return .installation(participant: participantID, source: sourceID, registration: installation.registrationID)
        }
        return .source(participant: participantID, source: sourceID)
    }

    var scopes: RecoveryJournalScopes { .init(read: Array(scope.ancestors), write: [scope]) }

    var action: AuditEvent.Action { installation == nil ? .sourceRevoked : .sourceInstallationRevoked }

    // The immutable audit is also the native tombstone when replay omits the original row.
    // Prefix fields permit registration to check logical ownership even if the participant row was omitted.
    var markerPrefix: String {
        "source-retirement.v1:\(principalID?.uuidString.lowercased() ?? "local"):\(repositoryKind.rawValue):"
    }

    func validate(journal: Bool = true) throws {
        guard !journal || principalID != nil,
              repositoryKind == .healthKit || repositoryKind == .sensorKit, keyEpoch == "1",
              sourceCreatedAtMicroseconds > 0, sourceCreatedAtMicroseconds < 253_402_300_800_000_000,
              installation.map({ $0.createdAtMicroseconds >= sourceCreatedAtMicroseconds
                  && $0.createdAtMicroseconds < 253_402_300_800_000_000 }) ?? true else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func validate(_ effect: RecoverySourceRetirementEffect) throws {
        try validate()
        try effect.validate()
        guard effect.effectiveAtMicroseconds >= (installation?.createdAtMicroseconds ?? sourceCreatedAtMicroseconds) else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func version(_ effective: Int64) -> String {
        markerPrefix + "\(keyID.uuidString.lowercased()):\(sourceCreatedAtMicroseconds):\(installation?.createdAtMicroseconds ?? 0):\(effective)"
    }

    func event(context: AuditEvent.Context, effective: Int64) -> AuditEvent {
        .init(
            context: context,
            action: action,
            scope: .participantSource(participantID: participantID, sourceBindingID: sourceID),
            target: .init(id: targetID, version: version(effective))
        )
    }
}
