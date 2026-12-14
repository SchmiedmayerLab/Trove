//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import TroveAPITypes


/// Reads the participant's source facts for the windows of one enrollment. It discloses only facts about sources of a
/// window's own requirement: participant app sources of its repository, or the exact provider registration the consent
/// names. Facts that do not depend on the window are read once per enrollment.
struct CollectionSourceEvidence {
    private struct Connection {
        let id: UUID
        let failure: CollectionWindowEvidence.Failure?
        let attempt: ProviderConnectionService.CollectionAttempt?
    }

    let database: any Database
    let sql: any SQLDatabase
    let participantID: UUID
    let enrollmentID: UUID
    let studyID: UUID
    let now: Date
    private var apps: [String: CollectionWindowEvidence.Source] = [:]
    private var connections: [UUID: Connection?] = [:]

    init(database: any Database, sql: any SQLDatabase, participantID: UUID, enrollmentID: UUID, studyID: UUID, now: Date) {
        self.database = database
        self.sql = sql
        self.participantID = participantID
        self.enrollmentID = enrollmentID
        self.studyID = studyID
        self.now = now
    }

    /// The native repository of a participant app stream, or nil for a legacy requirement without a stream.
    static func repositoryKind(_ requirement: PublishedCollectionPolicy.ResolvedRequirement) -> String? {
        guard let token = requirement.sourceTypeIdentifier else {
            return nil
        }
        let sensorKit = CollectionObservationProfile(rawValue: requirement.profile)?.sensorKitSources.contains { $0.sourceToken == token }
        return sensorKit == true ? "sensorkit" : "healthkit"
    }

    mutating func evidence(
        for requirement: PublishedCollectionPolicy.ResolvedRequirement, scanEnd: Date
    ) async throws -> CollectionWindowEvidence.Source {
        if let registrationID = requirement.providerRegistrationID {
            return try await provider(registrationID: registrationID, requirement: requirement, scanEnd: scanEnd)
        }
        let repository = Self.repositoryKind(requirement)
        if let known = apps[repository ?? ""] {
            return known
        }
        let source = try await participantApp(repository: repository)
        apps[repository ?? ""] = source
        return source
    }

    private func participantApp(repository: String?) async throws -> CollectionWindowEvidence.Source {
        let kind = SourceKind.participantApp.rawValue
        let sources: SQLQueryString = repository.map { "s.kind = \(bind: kind) AND s.repository_kind = \(bind: $0)" } ?? "s.kind = \(bind: kind)"
        let row = try await sql.raw("""
            SELECT COUNT(*) AS sources, COUNT(s.revoked_at) AS revoked, MAX(s.revoked_at) AS last_revoked
            FROM source_bindings s
            WHERE s.participant_id = \(bind: participantID) AND \(sources) AND s.created_at <= \(bind: now)
            """)
            .first()
        guard let row else { throw ServerError.unexpectedError }
        let count = try row.decode(column: "sources", as: Int.self)
        guard count > 0 else {
            return .unknown
        }
        let revokedAt = try row.decode(column: "revoked", as: Int.self) == count ? row.decode(column: "last_revoked", as: Date?.self) : nil
        let eligible = StudyDataQuery.eligibleOutputs(
            studyID: studyID, versions: .current, on: sql, matching: "e.id = \(bind: enrollmentID) AND \(sources)"
        )
        let latest = try await sql.raw("""
            WITH eligible AS (\(eligible))
            SELECT MAX(g.accepted_at) AS latest FROM eligible o
            JOIN study_data_grants g ON g.node_id = o.node_id AND g.enrollment_id = o.enrollment_id
            """)
            .first()
        return .participantApp(revokedAt: revokedAt, lastDelivery: try latest?.decode(column: "latest", as: Date?.self))
    }

    private mutating func provider(
        registrationID: UUID, requirement: PublishedCollectionPolicy.ResolvedRequirement, scanEnd: Date
    ) async throws -> CollectionWindowEvidence.Source {
        let connection: Connection?
        if let known = connections[registrationID] {
            connection = known
        } else {
            connection = try await self.connection(registrationID: registrationID)
            connections[registrationID] = connection
        }
        guard let connection, let token = requirement.sourceTypeIdentifier else {
            return .unknown
        }
        let covered = try await ProviderCoverageStore(connectionID: connection.id, sourceToken: token, sql: sql)
            .coveredThrough(profile: requirement.profile, window: requirement.start..<scanEnd, purpose: .ordinary)
        var failure = connection.failure
        var postponed = false
        // The worker reports one stream's latest attempt; it says nothing about the account's other streams.
        if failure == nil, let attempt = connection.attempt, attempt.sourceTypeIdentifier == token {
            switch attempt.outcome {
            case .transientFailure, .sourceBlocked: failure = .providerError
            case .authorizationChanged: failure = .reauthorizationRequired
            case .deferred, .capacityBlocked: postponed = true
            case .scheduled, .accepted, .noCurrentDemand: break
            }
        }
        return .provider(coveredThrough: covered, failure: failure, postponed: postponed)
    }

    private func connection(registrationID: UUID) async throws -> Connection? {
        // A participant has at most one connection per registration that is not disconnected. Credentials are not read.
        let row = try await sql.raw("""
            SELECT id, status, refresh_state, next_attempt FROM provider_connections
            WHERE participant_id = \(bind: participantID) AND registration_id = \(bind: registrationID) AND created_at <= \(bind: now)
            ORDER BY CASE WHEN status = 'disconnected' THEN 1 ELSE 0 END, created_at DESC, id
            LIMIT 1
            """)
            .first()
        guard let row else {
            return nil
        }
        let id = try row.decode(column: "id", as: UUID.self)
        guard let status = ProviderConnection.Status(rawValue: try row.decode(column: "status", as: String.self)),
              let refresh = ProviderConnection.RefreshState(rawValue: try row.decode(column: "refresh_state", as: String.self)) else {
            throw ProviderFailure.unavailable
        }
        let failure: CollectionWindowEvidence.Failure? = switch status {
        case .disconnected: .providerDisconnected
        case .reauthorizationRequired: .reauthorizationRequired
        case .active: refresh == .uncertain ? .reauthorizationRequired : nil
        }
        let attempt = try await ProviderConnectionService.collectionAttempt(
            connectionID: id, nextAttempt: row.decode(column: "next_attempt", as: Date.self), on: database
        )
        return .init(id: id, failure: failure, attempt: attempt)
    }
}
