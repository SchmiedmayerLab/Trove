//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import GroveFHIRContract
import GroveProviderFHIR
import SQLKit
import TroveAPITypes


/// The versions seen of each source record. The same upstream content and converter facts retain one conversion instant
/// across queries, retries and restarts. Content that returns after a different version is a new version, so the instants
/// of one record always increase.
struct ProviderConversionLedger: Sendable {
    let database: any Database
    let authority: ProviderWorkerAuthority
    let producer: ExchangeProducer
    let scope: ProviderConversionContext.Scope
    let facts: ProviderAcquisitionFacts
    let acquiredAt: Date

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whole milliseconds, and always later than the previous version of the record.
    private static func instant(acquiredAt: Date, after previous: Date?) -> Date {
        let acquired = (acquiredAt.timeIntervalSince1970 * 1000).rounded(.down)
        let earliest = previous.map { ($0.timeIntervalSince1970 * 1000).rounded() + 1 } ?? acquired
        return Date(timeIntervalSince1970: max(acquired, earliest) / 1000)
    }

    func instant(sourceToken: String, nativeID: String, evidence: Data) async throws -> Date {
        guard !nativeID.isEmpty, nativeID.utf8.count <= 512, !evidence.isEmpty else { throw ProviderFailure.invalidPayload }
        guard evidence.count <= EventSubmissionLimits.maximumEventBytes else { throw ProviderFailure.capacityExceeded }
        let fingerprint = Self.digest(evidence)
        let converterDigest = Self.digest(Data(try ProviderSQL.encode(facts, maximumBytes: 16_384).utf8))
        return try await database.transaction { transaction in
            let authorized = try await authority.lock(on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            let nativeDigest = try nativeDigest(sourceToken: sourceToken, nativeID: nativeID, source: authorized.source)
            let latest = try await latest(sourceToken: sourceToken, nativeDigest: nativeDigest, sourceID: authorized.source.id, on: sql)
            let previous = try latest?.decode(column: "converted_at", as: Date.self)
            if let latest, let previous, try latest.decode(column: "content_fingerprint", as: String.self) == fingerprint,
               try latest.decode(column: "converter_fingerprint", as: String.self) == converterDigest {
                guard try latest.decode(column: "source_evidence", as: Data.self) == evidence else { throw ProviderFailure.fenced }
                return previous
            }
            let retained = Self.instant(acquiredAt: acquiredAt, after: previous)
            try await sql.raw("""
                INSERT INTO provider_conversion_instants (
                    id, source_id, source_token, native_identifier_digest, content_fingerprint, converter_fingerprint, source_evidence, converted_at
                ) VALUES (
                    \(bind: UUID()), \(bind: authorized.source.id), \(bind: sourceToken), \(bind: nativeDigest),
                    \(bind: fingerprint), \(bind: converterDigest), \(bind: evidence), \(bind: retained)
                )
                """)
                .run()
            return retained
        }
    }

    /// Whether a version of this record was converted before.
    func contains(sourceToken: String, nativeID: String) async throws -> Bool {
        try await database.transaction { transaction in
            let authorized = try await authority.lock(on: transaction)
            let nativeDigest = try nativeDigest(sourceToken: sourceToken, nativeID: nativeID, source: authorized.source)
            let latest = try await latest(
                sourceToken: sourceToken, nativeDigest: nativeDigest, sourceID: authorized.source.id, on: ProviderSQL.sql(transaction)
            )
            return latest != nil
        }
    }

    private func nativeDigest(sourceToken: String, nativeID: String, source: SourceBinding) throws -> String {
        guard let provider = ConnectedProvider(rawValue: source.repositoryKind.rawValue) else { throw ProviderFailure.fenced }
        let context = ProviderConversionContext(producer: producer, scope: scope, instant: acquiredAt, sourceTimeZone: .gmt)
        let identity = try context.sourceIdentity(provider: provider.converter, sourceType: sourceToken, nativeRecordID: nativeID)
        // Hash only an already opaque identifier, never the participant's clear upstream key.
        return Self.digest(Data(identity.identifier.identifier.value.utf8))
    }

    private func latest(
        sourceToken: String, nativeDigest: String, sourceID: UUID, on sql: any SQLDatabase
    ) async throws -> (any SQLRow)? {
        try await sql.raw("""
            SELECT converted_at, source_evidence, content_fingerprint, converter_fingerprint FROM provider_conversion_instants
            WHERE source_id = \(bind: sourceID) AND source_token = \(bind: sourceToken)
                AND native_identifier_digest = \(bind: nativeDigest) ORDER BY converted_at DESC LIMIT 1
            """)
            .first()
    }
}
