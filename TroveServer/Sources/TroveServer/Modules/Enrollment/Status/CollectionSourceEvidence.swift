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
        let attempt: ProviderConnectionService.Attempt?
    }

    let database: any Database
    let sql: any SQLDatabase
    let participantID: UUID
    let enrollmentID: UUID
    let studyID: UUID
    /// Whether the study still collects data. A withdrawn enrollment has no collection status.
    let isCollected: Bool
    let now: Date
    private var apps: [String: CollectionWindowEvidence.Source] = [:]
    private var connections: [UUID: Connection?] = [:]

    init(
        database: any Database, sql: any SQLDatabase, participantID: UUID, enrollmentID: UUID, studyID: UUID, isCollected: Bool, now: Date
    ) {
        self.database = database
        self.sql = sql
        self.participantID = participantID
        self.enrollmentID = enrollmentID
        self.studyID = studyID
        self.isCollected = isCollected
        self.now = now
    }

    /// The native repository of a participant app stream.
    static func repositoryKind(_ requirement: PublishedCollectionPolicy.ResolvedRequirement) -> String {
        let token = requirement.sourceTypeIdentifier
        let sensorKit = CollectionObservationProfile(rawValue: requirement.profile)?.sensorKitSources.contains { $0.sourceToken == token }
        return sensorKit == true ? "sensorkit" : "healthkit"
    }

    mutating func evidence(
        for requirement: PublishedCollectionPolicy.ResolvedRequirement
    ) async throws -> CollectionWindowEvidence.Source {
        if let registrationID = requirement.providerRegistrationID {
            return try await provider(registrationID: registrationID, requirement: requirement)
        }
        let repository = Self.repositoryKind(requirement)
        if let known = apps[repository] {
            return known
        }
        let source = try await participantApp(repository: repository)
        apps[repository] = source
        return source
    }

    private func participantApp(repository: String) async throws -> CollectionWindowEvidence.Source {
        let sources: SQLQueryString = "s.kind = \(bind: SourceKind.participantApp.rawValue) AND s.repository_kind = \(bind: repository)"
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
        registrationID: UUID, requirement: PublishedCollectionPolicy.ResolvedRequirement
    ) async throws -> CollectionWindowEvidence.Source {
        let connection: Connection?
        if let known = connections[registrationID] {
            connection = known
        } else {
            connection = try await self.connection(registrationID: registrationID)
            connections[registrationID] = connection
        }
        guard let connection else {
            return .unknown
        }
        // The connection can serve other studies or be retired, so its present state says nothing about this window.
        guard isCollected else {
            return .collectionEnded
        }
        let store = ProviderCheckpointStore(connectionID: connection.id, sql: sql)
        let window = [try ProviderDemandStore.demand(requirement, consentID: enrollmentID, asOf: now)]
        let accepted = try await store.acceptedThrough(window)
        var history = try await store.history(window)
        var failure = connection.failure
        // Nothing loads or retries until the participant connects or authorizes again.
        if failure != nil, history != .complete { history = nil }
        if failure == nil {
            // One feed serves every source of the account, so its failure concerns each of them.
            switch connection.attempt?.outcome {
            case .transientFailure, .capacityExceeded, .sourceFailure: failure = .providerError
            case .authorizationChanged: failure = .reauthorizationRequired
            case .waiting, .accepted, .noCurrentDemand, nil: failure = history == .failing ? .providerError : nil
            }
        }
        return .provider(acceptedThrough: accepted, history: history, failure: failure)
    }

    private func connection(registrationID: UUID) async throws -> Connection? {
        // A participant has at most one connection per registration that is not disconnected. Credentials are not read.
        let row = try await sql.raw("""
            SELECT id, status, refresh_state FROM provider_connections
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
        return .init(id: id, failure: failure, attempt: try await ProviderConnectionService.attempt(connectionID: id, on: database))
    }
}
