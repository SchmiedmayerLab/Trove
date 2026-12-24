// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import TroveAPITypes


/// No study can receive a submission anymore, although every target was authorized.
///
/// Admission detects this before writing custody or grants. The device removes its copy only on the exact binding.
struct CollectionClosedRefusal: Error {
    /// A deleted or newer record version leaves nothing to add for a study that joined later.
    static let recordReplaced = Self(
        events: [], title: "Record Version Replaced", detail: "The record was deleted or has a newer version"
    )

    let events: [AuditEvent]
    let title: String
    let detail: String

    /// The open studies would not admit the submission alone either.
    static func closed(_ events: [AuditEvent], openStudies: Bool) -> Self {
        openStudies
            ? .init(events: events, title: "Record Coverage Incomplete", detail: "The remaining open studies do not cover the submitted record")
            : .init(events: events, title: "Data Collection Closed", detail: "The study has closed data collection")
    }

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
        transferClosure: String? = nil,
        _ admission: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        guard !database.inTransaction else {
            throw ServerError.unexpectedError
        }
        let outcome: Result<Value, ServerError> = try await database.transaction { transaction in
            do {
                return .success(try await admission(transaction))
            } catch let refusal as CollectionClosedRefusal {
                for event in refusal.events {
                    try await AuditRepository.recordMutation(event, on: transaction)
                }
                return .failure(ServerError(
                    status: .gone,
                    title: refusal.title,
                    detail: refusal.detail,
                    eventClosure: try eventClosure?(),
                    transferClosure: transferClosure
                ))
            }
        }
        return try outcome.get()
    }
}
