//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import TroveAPIServer


enum AccountAttributeStore {
    typealias Version = (observationID: UUID, value: Components.Schemas.AccountAttributeValue)

    private static let reservedIdentityMessage = "Disclosed observation identity is reserved"

    /// The schema owner's retention policy in microseconds; `nil` keeps observations for the account lifetime.
    static func retention(on sql: any SQLDatabase) async throws -> Int64? {
        guard let row = try await sql.raw("SELECT retention_us FROM account_attribute_policy WHERE id = 1").first() else {
            throw ServerError.internalServerError("Account attribute retention policy is missing")
        }
        let retention = try row.decode(column: "retention_us", as: Int64?.self)
        guard retention.map({ $0 > 0 }) ?? true else {
            throw ServerError.internalServerError("Account attribute retention policy is invalid")
        }
        return retention
    }

    /// The first unexpired read instant in microseconds. Without expiry, all representable times are retained.
    private static func firstRetainedInstant(at now: Date, on sql: any SQLDatabase) async throws -> Int64 {
        guard let retention = try await retention(on: sql) else {
            return .min
        }
        return try microseconds(now) - retention + 1
    }

    static func microseconds(_ date: Date) throws -> Int64 {
        guard let result = Int64(exactly: (date.timeIntervalSince1970 * 1_000_000).rounded()) else {
            throw ServerError.badRequest("Invalid observation time")
        }
        return result
    }

    /// Admits a read stamped up to the forward skew ahead of the server clock and defers a later one until then.
    /// Older reads are admitted at their own time. An invalid value is refused for good.
    static func validate(_ observation: Components.Schemas.AccountAttributeObservation, at now: Date, forwardSkew: TimeInterval) throws {
        let value = observation.value
        let maximum: Int
        switch observation.attribute {
        case .biologicalSex: maximum = 3
        case .bloodType: maximum = 8
        case .fitzpatrickSkinType: maximum = 6
        case .wheelchairUse: maximum = 2
        case .dateOfBirth:
            guard value.utf8.count == 10,
                  let day = try? Date.ISO8601FormatStyle().parse(value + "T00:00:00Z"),
                  day.formatted(.iso8601).prefix(10) == value, day <= now else {
                throw ServerError.badRequest("Invalid birth date")
            }
            try requireReached(observation.observedAt, at: now, forwardSkew: forwardSkew)
            return
        }
        guard let code = Int(value), (1...maximum).contains(code), String(code) == value else {
            throw ServerError.badRequest("Unknown characteristic value")
        }
        try requireReached(observation.observedAt, at: now, forwardSkew: forwardSkew)
    }

    private static func requireReached(_ observedAt: Date, at now: Date, forwardSkew: TimeInterval) throws {
        guard observedAt <= now.addingTimeInterval(forwardSkew) else {
            throw ServerError.deferred(
                until: observedAt.addingTimeInterval(-forwardSkew),
                asOf: now,
                title: "Observation Time Not Reached",
                detail: "Retry when server time reaches the observation time"
            )
        }
    }

    private static func healthKitSource(
        id: UUID, participantID: UUID, proof: SourceInstallationProof, on database: any Database
    ) async throws -> SourceBinding {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        guard let row = try await sql.raw("""
            SELECT * FROM source_bindings WHERE id = \(bind: id) AND participant_id = \(bind: participantID)
            """)
            .first() else { throw ServerError.notFound("Source binding not found") }
        let source = try SourceBinding(row: row)
        guard source.kind == .participantApp, source.repositoryKind == .healthKit else {
            throw ServerError.notFound("HealthKit source binding not found")
        }
        _ = try await proof.validate(source: source, on: database)
        return source
    }

    static func observe(
        _ observation: Components.Schemas.AccountAttributeObservation,
        sourceID: UUID,
        proof: SourceInstallationProof,
        settings: AccountAttributeSettings,
        on database: any Database
    ) async throws {
        let actor = try AuthContext.checkIsParticipant()
        let id = try observation.observationId.requireId()
        try await database.transaction { transaction in
            let participantID = try await SourceBindingService.lockParticipant(actor, on: transaction)
            _ = try await healthKitSource(id: sourceID, participantID: participantID, proof: proof, on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let now = Date()
            let instant = try microseconds(observation.observedAt)
            let earliest = try await firstRetainedInstant(at: now, on: sql)
            guard instant >= earliest else {
                throw ServerError.conflict("Observation precedes the retained account history")
            }
            if try await isExactRetry(observation, participantID: participantID, sourceID: sourceID, proof: proof, on: sql) {
                return
            }
            try validate(observation, at: now, forwardSkew: settings.forwardSkew)
            let retained = try await sql.raw("""
                SELECT count(*) AS retained FROM account_attribute_observations
                WHERE participant_id = \(bind: participantID) AND attribute = \(bind: observation.attribute.rawValue)
                    AND observed_us >= \(bind: earliest)
                """)
                .first()
            let count = try retained?.decode(column: "retained", as: Int.self) ?? 0
            guard count < settings.maximumObservations else { throw ServerError.conflict("Account attribute observation limit reached") }
            try await insertNewObservation("""
                INSERT INTO account_attribute_observations
                (participant_id, source_id, registration_id, observation_id, attribute, value, observed_us)
                VALUES (\(bind: participantID), \(bind: sourceID), \(bind: proof.registrationID), \(bind: id),
                        \(bind: observation.attribute.rawValue), \(bind: observation.value), \(bind: instant))
                """, on: sql)
            try await AuditRepository.recordMutation(.init(
                context: actor.auditContext,
                action: .accountAttributeObserved,
                scope: .participantSource(participantID: participantID, sourceBindingID: sourceID),
                target: .init(id: id)
            ), on: transaction)
        }
    }

    /// The database enforces receipt reservations without granting the serving role receipt reads.
    private static func insertNewObservation(_ statement: SQLQueryString, on sql: any SQLDatabase) async throws {
        do {
            try await sql.raw(statement).run()
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "23505"
            && error.serverInfo?[.message] == reservedIdentityMessage {
            throw ServerError.conflict(reservedIdentityMessage)
        } catch let error as SQLiteError where error.reason == .constraintTriggerFailed && error.message == reservedIdentityMessage {
            throw ServerError.conflict(reservedIdentityMessage)
        }
    }

    /// An exact retry changes nothing; reusing an observation UUID for any other content is a conflict.
    private static func isExactRetry(
        _ observation: Components.Schemas.AccountAttributeObservation,
        participantID: UUID,
        sourceID: UUID,
        proof: SourceInstallationProof,
        on sql: any SQLDatabase
    ) async throws -> Bool {
        let id = try observation.observationId.requireId()
        guard let row = try await sql.raw("""
            SELECT source_id, registration_id, attribute, value, observed_us FROM account_attribute_observations
            WHERE participant_id = \(bind: participantID) AND observation_id = \(bind: id)
            """)
            .first() else {
            return false
        }
        guard try row.decode(column: "source_id", as: UUID.self) == sourceID,
              try row.decode(column: "registration_id", as: UUID.self) == proof.registrationID,
              try row.decode(column: "attribute", as: String.self) == observation.attribute.rawValue,
              try row.decode(column: "value", as: String.self) == observation.value,
              try row.decode(column: "observed_us", as: Int64.self) == microseconds(observation.observedAt) else {
            throw ServerError.conflict("Observation identity already used")
        }
        return true
    }

    /// Versions in device read order: the first read and every changed value, including a reversion. Ties break by
    /// installation UUID, then observation UUID, so every server derives the same history from the same reads.
    static func history(
        participantID: UUID, attribute: Components.Schemas.AccountAttribute, at now: Date, on sql: any SQLDatabase
    ) async throws -> [Version] {
        let earliest = try await firstRetainedInstant(at: now, on: sql)
        let versions = versionQuery(participantID: participantID, attribute: attribute, earliest: earliest)
        return try await sql.raw("""
            \(versions) ORDER BY observed_us, registration_id, observation_id
            """)
            .all()
            .map(decodeVersion)
    }

    static func current(
        participantID: UUID, attribute: Components.Schemas.AccountAttribute, at now: Date, on sql: any SQLDatabase
    ) async throws -> Version? {
        let earliest = try await firstRetainedInstant(at: now, on: sql)
        let versions = versionQuery(participantID: participantID, attribute: attribute, earliest: earliest)
        return try await sql.raw("""
            \(versions) ORDER BY observed_us DESC, registration_id DESC, observation_id DESC LIMIT 1
            """)
            .first()
            .map(decodeVersion)
    }

    private static func versionQuery(
        participantID: UUID, attribute: Components.Schemas.AccountAttribute, earliest: Int64
    ) -> SQLQueryString {
        """
            SELECT observation_id, observed_us, value, registration_id FROM (
                SELECT observation_id, registration_id, observed_us, value,
                    lag(value) OVER (ORDER BY observed_us, registration_id, observation_id) AS preceding
                FROM account_attribute_observations
                WHERE participant_id = \(bind: participantID) AND attribute = \(bind: attribute.rawValue) AND observed_us >= \(bind: earliest)
            ) observations WHERE preceding IS NULL OR preceding <> value
            """
    }

    private static func decodeVersion(_ row: any SQLRow) throws -> Version {
        try (row.decode(column: "observation_id", as: UUID.self), .init(
            value: row.decode(column: "value", as: String.self),
            observedAt: Date(timeIntervalSince1970: Double(row.decode(column: "observed_us", as: Int64.self)) / 1_000_000)
        ))
    }
}
