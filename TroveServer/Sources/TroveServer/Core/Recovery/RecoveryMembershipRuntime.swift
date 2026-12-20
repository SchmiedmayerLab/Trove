// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


/// The membership slice needs an independently established writer and principal mapping. No deployment
/// currently supplies that authority. A future composition root must also reconcile history before admission.
enum RecoveryMembershipMode: Sendable {
    case inactive
    case active(RecoveryMembershipRuntime)

    /// Refuse configured or partially configured recovery until the production composition root is complete.
    static func requireInactiveConfiguration(_ environment: [String: String]) throws {
        let settings = environment.filter {
            $0.key.hasPrefix("TROVE_RECOVERY_") || $0.key.hasPrefix("RECOVERY_")
        }
        guard settings.isEmpty || settings == ["TROVE_RECOVERY_MODE": "inactive"] else {
            throw RecoveryGateError.inactive
        }
    }
}


struct RecoveryMembershipRuntime: Sendable {
    typealias PrincipalResolver = @Sendable (AuditActor, any Database) async throws -> UUID

    let gates: RecoveryGateRepository
    let journal: RecoveryJournal
    /// Resolve an opaque, stable principal ID from verified mapping evidence on the supplied SQL transaction.
    /// No external I/O or identity claims enter the journal during this callback.
    let principal: PrincipalResolver
    private let firstSequence: UInt64

    init(
        gates: RecoveryGateRepository,
        store: any RecoveryJournalStore,
        epochStarts: [RecoveryJournal.EpochStart],
        principal: @escaping PrincipalResolver
    ) throws {
        guard let start = epochStarts.last, gates.attemptPool != nil else { throw RecoveryGateError.inactive }
        self.gates = gates
        self.journal = try RecoveryJournal(store: store, reservationAuthority: gates, binding: gates.writer, epochStarts: epochStarts)
        self.principal = principal
        self.firstSequence = start.firstSequence
    }

    /// The record only suggests a slot. The durable authority decides whether dispatch may create
    /// the reservation or must verify a winner confirmed since this snapshot was read.
    func reserve(_ record: RecoveryGateRecord) async throws -> RecoveryJournalReservation {
        var sequence: UInt64
        if let existing = record.reservation {
            sequence = existing.sequence
        } else {
            sequence = try await gates.nextMembershipSequence(for: record.operation.id, minimum: firstSequence)
        }
        while true {
            try Task.checkCancellation()
            let reservation = try record.operation.reservation(binding: gates.writer, sequence: sequence)
            if try await journal.reserve(reservation) == .confirmed {
                return reservation
            }
            guard sequence < UInt64(Int64.max) else { throw RecoveryGateError.invalid }
            sequence += 1
        }
    }

    /// Only exact readback of committed outbox bytes may reopen the scope.
    func seal(_ result: RecoveryJournalResult, reservation: RecoveryJournalReservation) async throws {
        let _: Void? = try await seal(result, reservation: reservation, response: nil)
    }

    func seal<Value: Sendable>(
        _ result: RecoveryJournalResult,
        reservation: RecoveryJournalReservation,
        response: (@Sendable (any Database) async throws -> Value)?
    ) async throws -> Value? {
        try await journal.seal(result, for: reservation)
        guard let verified = try await journal.readResult(for: reservation), verified == result else {
            throw RecoveryJournalError.writeUnconfirmed
        }
        return try await gates.seal(reservation, verifiedResult: verified, response: response)
    }
}
