//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer


actor JournalTestStore: RecoveryJournalStore, RecoveryReservationAuthority {
    enum Failure: Error, Equatable {
        case alreadyExists
        case beforeWrite
        case afterWrite
        case afterWriteAndReadback
    }

    private struct Candidate {
        let reservation: RecoveryJournalReservation
        var decision: RecoveryJournal.ReservationDecision?
        var requiresReconciliation = false
    }

    private var objects: [String: Data] = [:]
    private var candidates: [String: Candidate] = [:]
    private var activeOperations = Set<String>()
    private var winners: [String: [UInt64: Data]] = [:]
    private var creating = Set<String>()
    private(set) var createAttempts = 0
    private var nextFailure: Failure?
    private var failReadback = false
    private var listingAddition: (key: String, bytes: Data)?
    private var omittedKey: String?

    var objectCount: Int { objects.count }

    func confirmedWinners(for binding: RecoveryJournalBinding, from first: UInt64, limit: Int) throws -> [Data] {
        let slots = winners[binding.prefix] ?? [:]
        return try slots.keys.filter { $0 >= first }.sorted().prefix(limit).enumerated().map { index, sequence in
            guard sequence - first == UInt64(index), let digest = slots[sequence] else { throw RecoveryJournalError.incompleteHistory }
            return digest
        }
    }

    func withExclusiveCandidate(
        _ reservation: RecoveryJournalReservation,
        predecessor: Data?,
        attempt: @Sendable (RecoveryJournal.CandidateAccess) async throws -> RecoveryJournal.ReservationDecision
    ) async throws -> RecoveryJournal.ReservationDecision {
        let key = reservation.binding.prefix + reservation.operationID.uuidString
        guard activeOperations.insert(key).inserted else { throw RecoveryGateError.pending }
        defer { activeOperations.remove(key) }
        try validate(reservation, key: key, predecessor: predecessor)
        let prefix = reservation.binding.prefix
        let sequence = reservation.sequence
        let slot = prefix + "reservations/" + String(sequence)
        let known = winners[prefix]?[sequence]
        guard known != nil || creating.insert(slot).inserted else { throw RecoveryGateError.pending }
        defer { if known == nil { creating.remove(slot) } }
        if candidates[key]?.reservation != reservation {
            candidates[key] = .init(reservation: reservation, decision: nil)
        }
        let access = known.map { RecoveryJournal.CandidateAccess.verify(winnerDigest: $0) } ?? .createIfAbsent
        // A failed dispatch leaves the candidate bound even if an earlier attempt observed an occupied slot.
        candidates[key]?.requiresReconciliation = true
        let decision = try await attempt(access)
        let winner: RecoveryJournalReservation
        switch decision {
        case .confirmed: winner = reservation
        case .occupied(let other): winner = other
        }
        let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner))
        guard known == nil || known == digest else { throw RecoveryJournalError.conflictingBytes }
        if let previous = candidates[key]?.decision, previous != decision {
            throw RecoveryJournalError.conflictingBytes
        }
        winners[prefix, default: [:]][sequence] = digest
        candidates[key]?.decision = decision
        candidates[key]?.requiresReconciliation = false
        return decision
    }

    private func validate(_ reservation: RecoveryJournalReservation, key: String, predecessor: Data?) throws {
        if let previous = candidates[key], previous.reservation != reservation {
            guard case .occupied = previous.decision,
                  previous.reservation.sequence < UInt64.max, previous.reservation.sequence + 1 == reservation.sequence,
                  previous.reservation.binding == reservation.binding, previous.reservation.scopes == reservation.scopes,
                  previous.reservation.operation == reservation.operation else { throw RecoveryJournalError.conflictingBytes }
            guard !previous.requiresReconciliation else { throw RecoveryGateError.mismatch }
        }
        let prefix = reservation.binding.prefix
        let sequence = reservation.sequence
        if sequence > 1 {
            guard let predecessor, let expected = winners[prefix]?[sequence - 1] else { throw RecoveryJournalError.missingReservation }
            guard predecessor == expected else { throw RecoveryJournalError.conflictingBytes }
        }
    }

    func failNextCreate(_ failure: Failure) {
        nextFailure = failure
    }

    func createIfAbsent(key: String, bytes: Data) throws {
        createAttempts += 1
        let failure = nextFailure
        nextFailure = nil
        if failure == .beforeWrite { throw Failure.beforeWrite }
        guard objects[key] == nil else { throw Failure.alreadyExists }
        objects[key] = bytes
        if let failure {
            failReadback = failure == .afterWriteAndReadback
            throw failure
        }
    }

    func read(key: String) throws -> Data? {
        if failReadback {
            failReadback = false
            throw Failure.afterWriteAndReadback
        }
        return objects[key]
    }

    func keys(prefix: String) -> [String] {
        let keys = objects.keys.filter { $0.hasPrefix(prefix) && $0 != omittedKey }.sorted()
        if let addition = listingAddition {
            objects[addition.key] = addition.bytes
            listingAddition = nil
        }
        return keys
    }

    func inject(key: String, record: some Encodable & Sendable) throws {
        try inject(key: key, bytes: RecoveryJournalEncoding.encode(record))
    }

    func inject(key: String, bytes: Data) {
        objects[key] = bytes
    }

    func remove(key: String) {
        objects.removeValue(forKey: key)
    }

    func addAfterNextListing(key: String, bytes: Data) {
        listingAddition = (key, bytes)
    }

    func omitFromListing(_ key: String?) {
        omittedKey = key
    }
}
