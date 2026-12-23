// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import TroveAPITypes


/// Closed studies leave a submission without enough coverage to admit it.
///
/// Admission detects this before writing custody or grants.
struct CollectionClosedRefusal: Error {
    static let gone = ServerError(status: .gone, title: "Data Collection Closed", detail: "The study has closed data collection")

    let events: [AuditEvent]
    let allTargetsClosed: Bool

    static func binding(
        _ event: ValidatedExchangeEvent, sourceID: UUID, installation: SourceInstallationProof, targets: [ClinicalEventTarget]
    ) throws -> String {
        try EventSubmissionCommitment.closureBinding(
            sourceID: sourceID,
            installationID: installation.registrationID,
            payloadSHA256: SHA256.hash(data: event.rawBytes).map { String(format: "%02x", $0) }.joined(),
            targetIntentSHA256: ClinicalEventIntent(targets: targets).sha256
        )
    }

    /// A provider worker's current demands exclude closed studies; a closure since then ends the worker's scope.
    static func endingProviderScope<Result>(_ admission: () async throws -> Result) async throws -> Result {
        do {
            return try await admission()
        } catch is CollectionClosedRefusal {
            throw ProviderFailure.scopeLost
        }
    }

    /// Commit the refusal audit while the installation, consent and lifecycle fences still hold.
    /// Return the problem from the transaction so it is thrown only after the audit commits.
    static func committing<Value: Sendable>(
        on database: any Database,
        eventClosure: (@Sendable () throws -> String)? = nil,
        _ admission: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        guard !database.inTransaction else {
            throw ServerError.unexpectedError
        }
        let outcome: Result<Value, ServerError> = try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            do {
                return .success(try await admission(transaction))
            } catch let refusal as CollectionClosedRefusal {
                for event in refusal.events {
                    try await AuditRepository.recordMutation(event, on: transaction)
                }
                guard refusal.allTargetsClosed else {
                    return .failure(ServerError(
                        status: .serviceUnavailable, title: "Record Coverage Incomplete", detail: "Open studies do not cover the submitted record"
                    ))
                }
                return .failure(ServerError(status: .gone, title: gone.title, detail: gone.detail, eventClosure: try eventClosure?()))
            }
        }
        return try outcome.get()
    }
}
