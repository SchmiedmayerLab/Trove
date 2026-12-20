//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// The dedicated journal namespace must provide immutable conditional writes and strongly consistent reads/listing.
/// A nil read means confirmed absence; transport or permission failures must throw instead.
protocol RecoveryJournalStore: Sendable {
    func createIfAbsent(key: String, bytes: Data) async throws
    func read(key: String) async throws -> Data?
    func keys(prefix: String) async throws -> [String]
}


/// The PostgreSQL pending-operation repository must implement this boundary. Exclusively own the operation's durable
/// row (including across process restarts) by environment, dataset generation and operation ID for the entire attempt.
/// The row binds the immutable request and candidate sequence before dispatch. Retain confirmed bindings after sealing;
/// advance a candidate by one only after durably recording a verified `.occupied` decision. An ambiguous attempt keeps
/// the same candidate. Rebuild these bindings from verified journal history before admitting a replacement writer.
/// Select access under the same durable lock that admits dispatch. A known winner requires readback
/// even when the caller observed an unconfirmed operation. Persist the exact decision before returning.
/// No scope or global SQL lock may be held during the attempt.
protocol RecoveryReservationAuthority: Sendable {
    /// Contiguous immutable digests from the requested sequence, bounded by the caller's history limit.
    func confirmedWinners(for binding: RecoveryJournalBinding, from first: UInt64, limit: Int) async throws -> [Data]

    func withExclusiveCandidate(
        _ reservation: RecoveryJournalReservation,
        predecessor: Data?,
        attempt: @Sendable (RecoveryJournal.CandidateAccess) async throws -> RecoveryJournal.ReservationDecision
    ) async throws -> RecoveryJournal.ReservationDecision
}


struct RecoveryJournalLimits: Sendable {
    /// Recovery fails closed at the limit. Complete history beyond this bound needs a bounded streaming replay.
    static let standard = Self(maximumObjects: 100_000, maximumPages: 2_000, maximumHistoryBytes: 64 * 1024 * 1024)

    let maximumObjects: Int
    let maximumPages: Int
    let maximumHistoryBytes: Int

    var isValid: Bool {
        (1...Self.standard.maximumObjects).contains(maximumObjects)
            && (1...Self.standard.maximumPages).contains(maximumPages)
            && (1...Self.standard.maximumHistoryBytes).contains(maximumHistoryBytes)
    }
}


enum RecoveryJournalRecordKey {
    case reservation(UInt64)
    case result(UInt64)

    init?(key: String, prefix: String) {
        guard key.hasPrefix(prefix) else {
            return nil
        }
        let path = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 2, let sequence = UInt64(path[1]), sequence > 0, path[1] == String(sequence) else {
            return nil
        }
        switch path[0] {
        case "reservations": self = .reservation(sequence)
        case "results": self = .result(sequence)
        default: return nil
        }
    }
}


struct RecoveryJournal: Sendable {
    /// Writer intervals come from independently verified epoch transitions. An epoch can end before reserving a slot.
    struct EpochStart: Sendable {
        let epoch: UInt64
        let firstSequence: UInt64
    }

    enum CandidateAccess: Equatable, Sendable {
        case createIfAbsent
        case verify(winnerDigest: Data)
    }

    enum ReservationDecision: Equatable, Sendable {
        case confirmed
        case occupied(RecoveryJournalReservation)
    }

    struct Entry: Equatable, Sendable {
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult?
    }

    struct History: Sendable {
        let entries: [Entry]

        var tip: UInt64 { entries.last?.reservation.sequence ?? 0 }

        var sealedPrefix: UInt64 {
            entries.first(where: { $0.result == nil }).map { $0.reservation.sequence - 1 } ?? tip
        }

        var pending: [UInt64] {
            entries.filter { $0.result == nil }.map(\.reservation.sequence)
        }
    }

    private struct Listing: Equatable {
        let reservations: [UInt64]
        let results: Set<UInt64>
    }

    private let store: any RecoveryJournalStore
    private let reservationAuthority: any RecoveryReservationAuthority
    private let binding: RecoveryJournalBinding
    private let epochStarts: [EpochStart]
    private let limits: RecoveryJournalLimits

    private var prefix: String { binding.prefix }

    init(
        store: any RecoveryJournalStore,
        reservationAuthority: any RecoveryReservationAuthority,
        binding: RecoveryJournalBinding,
        epochStarts: [EpochStart],
        limits: RecoveryJournalLimits = .standard
    ) throws {
        guard epochStarts.first?.firstSequence == 1, epochStarts.last?.epoch == binding.writerEpoch,
              (epochStarts.first?.epoch ?? 0) > 0,
              zip(epochStarts, epochStarts.dropFirst()).allSatisfy({
                  $0.0.epoch < $0.1.epoch && $0.0.firstSequence <= $0.1.firstSequence
              }), limits.isValid else {
            throw RecoveryJournalError.wrongBinding
        }
        self.store = store
        self.reservationAuthority = reservationAuthority
        self.binding = binding
        self.epochStarts = epochStarts
        self.limits = limits
    }

    /// The durable operation authority exclusively binds each operation ID to its candidate until its outcome is known.
    func reserve(_ reservation: RecoveryJournalReservation) async throws -> ReservationDecision {
        try reservation.validate()
        try requireCurrentWriter(reservation)
        let predecessor = try await predecessorDigest(for: reservation)
        return try await reservationAuthority.withExclusiveCandidate(reservation, predecessor: predecessor) { access in
            switch access {
            case .createIfAbsent:
                return try await append(reservation)
            case .verify(let digest):
                guard let winner = try await loadReservation(at: reservation.sequence) else {
                    throw RecoveryJournalError.missingReservation
                }
                guard try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner)) == digest else {
                    throw RecoveryJournalError.conflictingBytes
                }
                if winner == reservation {
                    return .confirmed
                }
                guard winner.operationID != reservation.operationID else { throw RecoveryJournalError.conflictingBytes }
                return .occupied(winner)
            }
        }
    }

    /// Read before admission so the authority can compare this exact observation before moving the candidate.
    private func predecessorDigest(for reservation: RecoveryJournalReservation) async throws -> Data? {
        guard reservation.sequence > 1, let previous = try await loadReservation(at: reservation.sequence - 1) else {
            return nil
        }
        guard previous.operationID != reservation.operationID else { throw RecoveryJournalError.conflictingBytes }
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(previous))
    }

    private func append(_ reservation: RecoveryJournalReservation) async throws -> ReservationDecision {
        let bytes = try RecoveryJournalEncoding.encode(reservation)
        let persisted = try await createAndRead(key: reservationKey(reservation.sequence), bytes: bytes)
        if persisted == bytes {
            return .confirmed
        }
        let winner = try decodeReservation(persisted, at: reservation.sequence)
        guard winner.operationID != reservation.operationID else { throw RecoveryJournalError.conflictingBytes }
        return .occupied(winner)
    }

    /// Only committed outbox bytes (or a proven no-effect outcome) may be passed here. Results have no dependency
    /// on earlier results, so another scope can seal while an earlier reservation is still pending.
    func seal(_ result: RecoveryJournalResult, for reservation: RecoveryJournalReservation) async throws {
        try requireCurrentWriter(reservation)
        try result.validate(reservation: reservation)
        try await requireStoredReservation(reservation)
        let bytes = try RecoveryJournalEncoding.encode(result)
        let persisted = try await createAndRead(key: resultKey(reservation.sequence), bytes: bytes)
        guard persisted == bytes else { throw RecoveryJournalError.conflictingBytes }
    }

    func readReservation(at sequence: UInt64) async throws -> RecoveryJournalReservation? {
        guard let reservation = try await loadReservation(at: sequence) else {
            return nil
        }
        let first = sequence == 1 ? sequence : sequence - 1
        let winners = try await reservationAuthority.confirmedWinners(for: binding, from: first, limit: sequence == 1 ? 1 : 2)
        if sequence > 1 {
            guard let previous = try await predecessorDigest(for: reservation), let expected = winners.first else {
                throw RecoveryJournalError.missingReservation
            }
            guard previous == expected else { throw RecoveryJournalError.conflictingBytes }
        }
        if winners.count == (sequence == 1 ? 1 : 2) {
            guard try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation)) == winners.last else {
                throw RecoveryJournalError.conflictingBytes
            }
        }
        return reservation
    }

    private func loadReservation(at sequence: UInt64) async throws -> RecoveryJournalReservation? {
        guard sequence > 0 else { throw RecoveryJournalError.invalidRecord }
        guard let bytes = try await read(key: reservationKey(sequence)) else {
            return nil
        }
        return try decodeReservation(bytes, at: sequence)
    }

    func readResult(for reservation: RecoveryJournalReservation) async throws -> RecoveryJournalResult? {
        try await requireStoredReservation(reservation)
        return try await loadResult(for: reservation)
    }

    /// Run under the external recovery fence. S3 pagination is not a snapshot, so compare two complete listings
    /// and verify the listed records with exact reads. The caller supplies a trusted minimum tip (e.g. the
    /// checkpoint's sealed prefix); a stable listing alone cannot prove that protected history was never truncated.
    func history(minimumTip: UInt64) async throws -> History {
        let listed = try await listRecords()
        guard UInt64(listed.reservations.count) == (listed.reservations.last ?? 0),
              (listed.reservations.last ?? 0) >= max(minimumTip, (epochStarts.last?.firstSequence ?? 1) - 1),
              listed.results.isSubset(of: listed.reservations) else {
            throw RecoveryJournalError.incompleteHistory
        }
        var entries: [Entry] = []
        var operations = Set<UUID>()
        var remainingBytes = limits.maximumHistoryBytes
        for sequence in listed.reservations {
            guard let reservationBytes = try await read(key: reservationKey(sequence)) else {
                throw RecoveryJournalError.incompleteHistory
            }
            let resultBytes = try await read(key: resultKey(sequence))
            let entryBytes = reservationBytes.count + (resultBytes?.count ?? 0)
            guard entryBytes <= remainingBytes else { throw RecoveryJournalError.historyLimitExceeded }
            remainingBytes -= entryBytes
            let reservation = try decodeReservation(reservationBytes, at: sequence)
            guard operations.insert(reservation.operationID).inserted else { throw RecoveryJournalError.incompleteHistory }
            guard (resultBytes != nil) == listed.results.contains(sequence) else { throw RecoveryJournalError.historyChanged }
            let result = try resultBytes.map { try decodeResult($0, for: reservation) }
            entries.append(.init(reservation: reservation, result: result))
        }
        let history = History(entries: entries)
        guard try await listRecords() == listed else { throw RecoveryJournalError.historyChanged }
        if history.tip < UInt64.max {
            let next = history.tip + 1
            guard try await read(key: reservationKey(next)) == nil, try await read(key: resultKey(next)) == nil else {
                throw RecoveryJournalError.historyChanged
            }
        }
        try await verifyConfirmedPrefix(entries)
        return history
    }
}


extension RecoveryJournal {
    private func verifyConfirmedPrefix(_ entries: [Entry]) async throws {
        // A restored checkpoint can precede the external tip. Every locally confirmed slot must
        // match its exact canonical bytes, including a reservation with no result yet.
        let known = try await reservationAuthority.confirmedWinners(for: binding, from: 1, limit: entries.count + 1)
        guard known.count <= entries.count else { throw RecoveryJournalError.incompleteHistory }
        for (entry, digest) in zip(entries, known) {
            guard try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(entry.reservation)) == digest else {
                throw RecoveryJournalError.conflictingBytes
            }
        }
    }

    private func requireCurrentWriter(_ reservation: RecoveryJournalReservation) throws {
        guard reservation.binding == binding, expectedEpoch(at: reservation.sequence) == binding.writerEpoch else {
            throw RecoveryJournalError.wrongBinding
        }
    }

    private func expectedEpoch(at sequence: UInt64) -> UInt64? {
        epochStarts.last(where: { $0.firstSequence <= sequence })?.epoch
    }

    private func decodeReservation(_ bytes: Data, at sequence: UInt64) throws -> RecoveryJournalReservation {
        let reservation = try RecoveryJournalEncoding.decode(RecoveryJournalReservation.self, from: bytes)
        try reservation.validate()
        guard reservation.sequence == sequence, reservation.binding.environmentID == binding.environmentID,
              reservation.binding.datasetGeneration == binding.datasetGeneration,
              reservation.binding.writerEpoch == expectedEpoch(at: sequence) else {
            throw RecoveryJournalError.wrongBinding
        }
        return reservation
    }

    private func requireStoredReservation(_ reservation: RecoveryJournalReservation) async throws {
        try reservation.validate()
        guard let persisted = try await readReservation(at: reservation.sequence) else {
            throw RecoveryJournalError.missingReservation
        }
        guard persisted == reservation else { throw RecoveryJournalError.conflictingBytes }
    }

    private func loadResult(for reservation: RecoveryJournalReservation) async throws -> RecoveryJournalResult? {
        guard let bytes = try await read(key: resultKey(reservation.sequence)) else {
            return nil
        }
        return try decodeResult(bytes, for: reservation)
    }

    private func decodeResult(_ bytes: Data, for reservation: RecoveryJournalReservation) throws -> RecoveryJournalResult {
        let result = try RecoveryJournalEncoding.decode(RecoveryJournalResult.self, from: bytes)
        try result.validate(reservation: reservation)
        return result
    }

    private func createAndRead(key: String, bytes: Data) async throws -> Data {
        try Task.checkCancellation()
        let created: Bool
        do {
            try await store.createIfAbsent(key: key, bytes: bytes)
            created = true
        } catch {
            // The request may have committed. A failed PUT is never evidence of absence or permission to advance.
            created = false
        }
        guard let persisted = try await read(key: key) else { throw RecoveryJournalError.writeUnconfirmed }
        guard !created || persisted == bytes else { throw RecoveryJournalError.conflictingBytes }
        return persisted
    }

    private func read(key: String) async throws -> Data? {
        do {
            let bytes = try await store.read(key: key)
            guard (bytes?.count ?? 0) <= RecoveryJournalEncoding.maximumBytes else { throw RecoveryJournalError.invalidRecord }
            return bytes
        } catch let error as RecoveryJournalError {
            throw error
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
    }

    private func listRecords() async throws -> Listing {
        let keys: [String]
        do {
            keys = try await store.keys(prefix: prefix)
        } catch let error as RecoveryJournalError {
            throw error
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
        guard keys.count <= limits.maximumObjects else { throw RecoveryJournalError.historyLimitExceeded }
        var reservations = Set<UInt64>()
        var results = Set<UInt64>()
        for key in keys {
            switch RecoveryJournalRecordKey(key: key, prefix: prefix) {
            case .reservation(let sequence) where reservations.insert(sequence).inserted: break
            case .result(let sequence) where results.insert(sequence).inserted: break
            default: throw RecoveryJournalError.incompleteHistory
            }
        }
        return Listing(reservations: reservations.sorted(), results: results)
    }

    private func reservationKey(_ sequence: UInt64) -> String { "\(prefix)reservations/\(sequence)" }

    private func resultKey(_ sequence: UInt64) -> String { "\(prefix)results/\(sequence)" }
}
