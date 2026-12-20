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


/// Bind the exact canonical restriction request and closure before assigning the journal slot.
/// The reservation envelope adds the writer, operation ID, scope sets and sequence.
struct RecoveryGateOperation: Equatable, Sendable {
    let id: UUID
    let request: RecoveryRestriction
    let scopes: RecoveryGateScopes

    var requestBytes: Data {
        get throws { try RecoveryJournalEncoding.encode(request) }
    }

    init(id: UUID, request: RecoveryMembershipOperation, scopes: RecoveryGateScopes) throws {
        try self.init(id: id, request: .membership(request), scopes: scopes)
    }

    init(id: UUID, request: RecoveryRestriction, scopes: RecoveryGateScopes) throws {
        try request.validate(scopes.journal)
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
        private enum CodingKeys: String, CodingKey {
            case team, study, participant, enrollment, source, registration, artifact, writing
            case providerRegistration = "provider_registration"
            case providerConnection = "provider_connection"
            case inferenceRoute = "inference_route"
            case browserSession = "browser_session"
            case inferenceConnection = "inference_connection"
        }

        var team: UUID?
        var study: UUID?
        var participant: UUID?
        var enrollment: UUID?
        var source: UUID?
        var registration: UUID?
        var artifact: UUID?
        var providerRegistration: UUID?
        var providerConnection: UUID?
        var inferenceRoute: UUID?
        var inferenceConnection: UUID?
        var browserSession: RecoveryBrowserSession?
        let writing: Bool

        var key: Key {
            get throws {
                if let browserSession {
                    guard self == Row(.browserSession(browserSession), writing: writing) else { throw RecoveryGateError.invalid }
                    return .browserSession(browserSession)
                }
                if let inferenceRoute {
                    guard study == nil, participant == nil, enrollment == nil, source == nil, registration == nil,
                          artifact == nil, providerRegistration == nil, providerConnection == nil else {
                        throw RecoveryGateError.invalid
                    }
                    switch (team, inferenceConnection) {
                    case (nil, nil): return .inferenceRoute(inferenceRoute)
                    case let (team?, connection?): return .inferenceConnection(team: team, route: inferenceRoute, connection: connection)
                    default: throw RecoveryGateError.invalid
                    }
                }
                guard inferenceConnection == nil else { throw RecoveryGateError.invalid }
                if let providerRegistration {
                    guard team == nil, study == nil, enrollment == nil, registration == nil, artifact == nil else {
                        throw RecoveryGateError.invalid
                    }
                    switch (participant, source, providerConnection) {
                    case (nil, nil, nil): return .providerRegistration(providerRegistration)
                    case let (participant?, source?, connection?):
                        return .providerConnection(
                            registration: providerRegistration,
                            participant: participant,
                            source: source,
                            connection: connection
                        )
                    default: throw RecoveryGateError.invalid
                    }
                }
                guard providerConnection == nil else { throw RecoveryGateError.invalid }
                switch (team, study, participant, enrollment, source, registration, artifact) {
                case (let team?, nil, nil, nil, nil, nil, nil): return .team(team)
                case let (team?, study?, nil, nil, nil, nil, nil): return .study(team: team, study: study)
                case let (team?, study?, participant?, enrollment?, nil, nil, nil):
                    return .enrollment(team: team, study: study, participant: participant, enrollment: enrollment)
                case (nil, nil, let participant?, nil, nil, nil, nil): return .participant(participant)
                case let (nil, nil, participant?, nil, source?, nil, nil): return .source(participant: participant, source: source)
                case let (nil, nil, participant?, nil, source?, registration?, nil):
                    return .installation(participant: participant, source: source, registration: registration)
                case let (team?, study?, nil, nil, nil, nil, artifact?):
                    return .studyArtifact(team: team, study: study, artifact: artifact)
                case let (nil, nil, participant?, nil, source?, nil, artifact?):
                    return .sourceArtifact(participant: participant, source: source, artifact: artifact)
                default: throw RecoveryGateError.invalid
                }
            }
        }

        init(_ key: Key, writing: Bool) {
            self.writing = writing
            switch key {
            case .browserSession(let session): self.browserSession = session
            case .team(let team): self.team = team
            case let .study(team, study): (self.team, self.study) = (team, study)
            case let .enrollment(team, study, participant, enrollment):
                (self.team, self.study, self.participant, self.enrollment) = (team, study, participant, enrollment)
            case .participant(let participant): self.participant = participant
            case let .source(participant, source): (self.participant, self.source) = (participant, source)
            case let .installation(participant, source, registration):
                (self.participant, self.source, self.registration) = (participant, source, registration)
            case let .studyArtifact(team, study, artifact): (self.team, self.study, self.artifact) = (team, study, artifact)
            case let .sourceArtifact(participant, source, artifact):
                (self.participant, self.source, self.artifact) = (participant, source, artifact)
            case .providerRegistration, .providerConnection, .inferenceRoute, .inferenceConnection:
                encodeIntegrationScope(key)
            }
        }

        private mutating func encodeIntegrationScope(_ key: Key) {
            switch key {
            case .providerRegistration(let registration): self.providerRegistration = registration
            case let .providerConnection(registration, participant, source, connection):
                (self.providerRegistration, self.participant, self.source, self.providerConnection) = (registration, participant, source, connection)
            case .inferenceRoute(let route): self.inferenceRoute = route
            case let .inferenceConnection(team, route, connection):
                (self.team, self.inferenceRoute, self.inferenceConnection) = (team, route, connection)
            default: preconditionFailure("Expected an integration recovery scope")
            }
        }
    }

    let read: Set<Key>
    let write: Set<Key>

    private var rows: [Row] {
        read.union(write).sorted { $0.lockIdentity < $1.lockIdentity }.map { Row($0, writing: write.contains($0)) }
    }

    var journal: RecoveryJournalScopes {
        .init(read: Array(read), write: Array(write))
    }

    var json: String {
        get throws { String(decoding: try JSONEncoder().encode(rows), as: UTF8.self) }
    }

    /// Add every ancestor before taking locks; an exclusive key overrides a shared dependency.
    init(read: Set<Key> = [], write: Set<Key> = []) throws {
        let requested = read.union(write)
        let all = requested.union(requested.flatMap(\.ancestors))
        guard !all.isEmpty, Set(all.map(\.lockIdentity)).count == all.count else { throw RecoveryGateError.invalid }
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
            read: Set(rows.filter { !$0.writing }.map { try $0.key }),
            write: Set(rows.filter(\.writing).map { try $0.key })
        )
        guard rows == self.rows else { throw RecoveryGateError.invalid }
    }
}
