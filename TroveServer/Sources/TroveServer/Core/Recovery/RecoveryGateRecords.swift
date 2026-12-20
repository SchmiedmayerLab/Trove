// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


enum RecoveryGateError: Error, Equatable {
    case unsupportedDatabase
    case invalid
    case inactive
    case pending
    case missingTarget
    case mismatch
}


/// Bind the exact canonical membership request and closure before assigning the journal slot.
/// The reservation envelope adds the writer, operation ID, scope sets and sequence.
struct RecoveryGateOperation: Equatable, Sendable {
    let id: UUID
    let request: RecoveryMembershipOperation
    let scopes: RecoveryGateScopes

    var requestBytes: Data {
        get throws { try RecoveryJournalEncoding.encode(request) }
    }

    init(id: UUID, request: RecoveryMembershipOperation, scopes: RecoveryGateScopes) throws {
        try request.validate()
        try scopes.journal.validate(team: request.teamID)
        self.id = id
        self.request = request
        self.scopes = scopes
    }

    init(_ reservation: RecoveryJournalReservation) throws {
        try reservation.validate()
        try self.init(id: reservation.operationID, request: reservation.operation, scopes: RecoveryGateScopes(journal: reservation.scopes))
    }

    func reservation(binding: RecoveryJournalBinding, sequence: UInt64) throws -> RecoveryJournalReservation {
        try .init(binding: binding, sequence: sequence, operationID: id, scopes: scopes.journal, operation: request)
    }
}


struct RecoveryGateRecord: Equatable, Sendable {
    let operation: RecoveryGateOperation
    let reservation: RecoveryJournalReservation?
    let winnerDigest: Data?
    let outbox: RecoveryJournalResult?
    let sealed: Bool
    let attemptID: UUID?
    let attemptQuiesced: Bool
}


struct RecoveryGateScopes: Equatable, Sendable {
    typealias Key = RecoveryScopeID

    private struct Row: Codable, Equatable {
        let team: UUID
        let study: UUID?
        let writing: Bool

        var key: Key {
            study.map { .study(team: team, study: $0) } ?? .team(team)
        }
    }

    let read: Set<Key>
    let write: Set<Key>

    private var rows: [Row] {
        let keys = read.union(write)
        let entries: [Row] = keys.map { key in
            switch key {
            case .team(let team): Row(team: team, study: nil, writing: write.contains(key))
            case let .study(team, study): Row(team: team, study: study, writing: write.contains(key))
            }
        }
        return entries.sorted {
            if ($0.study == nil) != ($1.study == nil) {
                return $0.study == nil
            }
            return ($0.study ?? $0.team).uuidString < ($1.study ?? $1.team).uuidString
        }
    }

    var journal: RecoveryJournalScopes {
        .init(read: Array(read), write: Array(write))
    }

    var json: String {
        get throws { String(decoding: try JSONEncoder().encode(rows), as: UTF8.self) }
    }

    /// Map the resulting sets to journal read/write keys. PostgreSQL locks all teams before all studies.
    init(read: Set<Key> = [], write: Set<Key> = []) throws {
        var all = read.union(write)
        var parents: [UUID: UUID] = [:]
        for case let .study(team, study) in all {
            guard parents.updateValue(team, forKey: study) == nil else { throw RecoveryGateError.invalid }
            all.insert(.team(team))
        }
        guard !all.isEmpty else { throw RecoveryGateError.invalid }
        self.read = all.subtracting(write)
        self.write = write
    }

    init(journal: RecoveryJournalScopes) throws {
        try self.init(read: Set(journal.read), write: Set(journal.write))
        guard self.journal == journal else { throw RecoveryGateError.invalid }
    }

    init(json: String) throws {
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.utf8))
        try self.init(
            read: Set(rows.filter { !$0.writing }.map(\.key)),
            write: Set(rows.filter(\.writing).map(\.key))
        )
        guard rows == self.rows else { throw RecoveryGateError.invalid }
    }
}
