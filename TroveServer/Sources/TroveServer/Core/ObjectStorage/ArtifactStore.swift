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
import OpenAPIRuntime
import SQLKit


/// Storage mechanics only. Domain services authorize the owner and purpose before calling.
struct ArtifactStore: Sendable {
    enum Failure: Error {
        case transactionRequired, operationInsideTransaction, invalidCleanupBatch, unsupportedDatabase
    }

    let database: any Database
    let storage: ObjectStorageService

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func byteCount(of body: HTTPBody, maximumBytes: Int) throws -> Int {
        guard case .known(let length) = body.length, let count = Int(exactly: length), (1...maximumBytes).contains(count) else {
            throw ServerError.badRequest("Artifact exceeds the supported size limit")
        }
        return count
    }

    private static func studyReference(
        _ body: HTTPBody, digest: String, purpose: ArtifactReference.Purpose, ownerID: UUID, scope: StudyArtifactScope
    ) throws -> ArtifactReference {
        guard purpose != .recording else { throw ServerError.badRequest("Recordings require participant source ownership") }
        return ArtifactReference(
            id: UUID(),
            ownerID: ownerID,
            purpose: purpose,
            digest: digest,
            byteCount: try Self.byteCount(of: body, maximumBytes: purpose.maximumBytes),
            scope: .study(scope)
        )
    }

    private static func verified(_ bytes: Data, _ reference: ArtifactReference) throws -> Data {
        guard bytes.count == reference.byteCount, digest(bytes) == reference.digest else {
            throw ServerError.internalServerError("Accepted artifact integrity check failed")
        }
        return bytes
    }

    func stage(
        _ data: Data, purpose: ArtifactReference.Purpose, ownerID: UUID, scope: StudyArtifactScope, now: Date = Date()
    ) async throws -> ArtifactReference {
        guard !database.inTransaction else { throw Failure.operationInsideTransaction }
        guard !data.isEmpty, data.count <= purpose.maximumBytes else {
            throw ServerError.badRequest("Artifact exceeds the supported size limit")
        }
        let reference = try Self.studyReference(HTTPBody(data), digest: Self.digest(data), purpose: purpose, ownerID: ownerID, scope: scope)
        try await saveReservation(reference, now: now)
        return try await uploadReserved(data, reference: reference)
    }

    func stage(
        _ body: HTTPBody, digest: String, purpose: ArtifactReference.Purpose, ownerID: UUID, scope: StudyArtifactScope, now: Date = Date()
    ) async throws -> ArtifactReference {
        let reference = try Self.studyReference(body, digest: digest, purpose: purpose, ownerID: ownerID, scope: scope)
        return try await stage(body, reference: reference, now: now)
    }

    /// Use the transaction that authorized this study artifact. Upload after that transaction commits.
    func reserveStudyArtifact(
        _ data: Data, purpose: ArtifactReference.Purpose, scope: StudyArtifactScope, now: Date
    ) async throws -> ArtifactReference {
        guard database.inTransaction else { throw Failure.transactionRequired }
        let reference = try Self.studyReference(
            HTTPBody(data), digest: Self.digest(data), purpose: purpose, ownerID: scope.studyID, scope: scope
        )
        try await saveReservation(reference, now: now)
        return reference
    }

    /// Stores transport bytes only. A ready object is not an accepted clinical record or a study disclosure grant.
    func stageRecording(
        _ body: HTTPBody, digest: String, scope: ParticipantArtifactScope, maximumBytes: Int, now: Date = Date()
    ) async throws -> ArtifactReference {
        guard (1...ArtifactReference.Purpose.recording.maximumBytes).contains(maximumBytes) else {
            throw ServerError.badRequest("Unsupported recording artifact limit")
        }
        let reference = ArtifactReference(
            id: UUID(),
            ownerID: scope.participantID,
            purpose: .recording,
            digest: digest,
            byteCount: try Self.byteCount(of: body, maximumBytes: maximumBytes),
            scope: .participantSource(scope)
        )
        return try await stage(body, reference: reference, now: now)
    }

    private func stage(_ body: HTTPBody, reference: ArtifactReference, now: Date) async throws -> ArtifactReference {
        guard !database.inTransaction else { throw Failure.operationInsideTransaction }
        // Commit the recovery locator before any request can reach object storage.
        try await saveReservation(reference, now: now)
        return try await uploadReserved(body, reference: reference)
    }

    private func saveReservation(_ reference: ArtifactReference, now: Date) async throws {
        let digest = reference.digest
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ServerError.badRequest("Artifact requires a lowercase SHA-256 digest")
        }
        try Task.checkCancellation()
        let record = StoredArtifact(reference: reference, expiresAt: now.addingTimeInterval(3600))
        try await record.save(on: database)
    }

    /// Uploads the archive bytes associated with a committed study reservation.
    func uploadReservedStudyArtifact(_ data: Data, reference: ArtifactReference) async throws {
        guard !database.inTransaction else { throw Failure.operationInsideTransaction }
        guard case .study = reference.scope, reference.purpose != .recording,
              data.count == reference.byteCount, Self.digest(data) == reference.digest,
              try await hasReservation(for: reference) else {
            throw ServerError.conflict("Study artifact upload reservation is unavailable")
        }
        _ = try await uploadReserved(data, reference: reference)
    }

    /// The recording transfer transaction commits this exact recovery row before streaming begins.
    func uploadReservedRecording(_ body: HTTPBody, reference: ArtifactReference) async throws {
        guard !database.inTransaction else { throw Failure.operationInsideTransaction }
        guard reference.purpose == .recording,
              try Self.byteCount(of: body, maximumBytes: reference.byteCount) == reference.byteCount,
              try await hasReservation(for: reference) else {
            throw ServerError.conflict("Recording upload reservation is unavailable")
        }
        _ = try await uploadReserved(body, reference: reference)
    }

    private func hasReservation(for reference: ArtifactReference) async throws -> Bool {
        guard let record = try await StoredArtifact.find(reference.id, on: database), record.state == .staging,
              record.expiresAt > Date(), record.ownerID == reference.ownerID, record.purpose == reference.purpose,
              record.digest == reference.digest, record.byteCount == reference.byteCount else {
            return false
        }
        return try record.reference().scope == reference.scope
    }

    /// Uploads bytes whose length and digest the server took itself, so every failure is one of the storage, also when it returns
    /// other bytes. The client can send the same request again. A conflict would tell the app to discard a signed consent.
    private func uploadReserved(_ data: Data, reference: ArtifactReference) async throws -> ArtifactReference {
        do {
            try await store(HTTPBody(data), reference: reference)
        } catch {
            try Task.checkCancellation()
            database.logger.error("Artifact not stored", metadata: [
                "purpose": .string(reference.purpose.rawValue), "errorType": .string(String(reflecting: type(of: error)))
            ])
            throw ServerError(status: .serviceUnavailable, title: "Upload Interrupted", detail: "The artifact could not be stored")
        }
        return try await makeReady(reference)
    }

    private func uploadReserved(_ body: HTTPBody, reference: ArtifactReference) async throws -> ArtifactReference {
        try await store(body, reference: reference)
        return try await makeReady(reference)
    }

    private func store(_ body: HTTPBody, reference: ArtifactReference) async throws {
        try Task.checkCancellation()
        let bounded = try BoundedObjectStorageBody.wrap(body, maximumBytes: reference.byteCount)
        try await storage.upload(body: bounded, key: reference.key, contentType: reference.purpose.contentType)
        try await storage.verify(key: reference.key, byteCount: reference.byteCount, digest: reference.digest)
    }

    private func makeReady(_ reference: ArtifactReference) async throws -> ArtifactReference {
        guard let sql = database as? any SQLDatabase else { throw Failure.unsupportedDatabase }
        let ready = try await sql.raw("""
            UPDATE stored_artifacts SET state = 'ready'
            WHERE id = \(bind: reference.id) AND state = 'staging' RETURNING id
            """)
            .first()
        guard ready != nil else {
            // Cleanup removed the reservation during the upload. The same bytes can be sent again.
            throw ServerError(status: .serviceUnavailable, title: "Upload Interrupted", detail: "Artifact staging has expired")
        }
        return reference
    }

    /// Must commit on the same handle as the referencing record and its audit event.
    func retain(_ reference: ArtifactReference, on transaction: any Database, now: Date = Date()) async throws {
        guard transaction.inTransaction else { throw Failure.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unsupportedDatabase }
        let retained = try await sql.raw("""
            UPDATE stored_artifacts SET state = 'retained', cleanup_after = NULL
            WHERE id = \(bind: reference.id) AND owner_id = \(bind: reference.ownerID)
              AND purpose = \(bind: reference.purpose.rawValue) AND digest = \(bind: reference.digest)
              AND byte_count = \(bind: reference.byteCount) AND \(reference.scope.matchingColumns) AND state = 'ready' AND expires_at > \(bind: now)
            RETURNING id
            """)
            .first()
        guard retained != nil else {
            // A publication candidate has to be validated again. A consent or a response is stored again when the client repeats it.
            guard reference.purpose == .publication else {
                throw ServerError(status: .serviceUnavailable, title: "Upload Interrupted", detail: "Artifact staging has expired")
            }
            throw ServerError.conflict("Artifact is not available for acceptance")
        }
    }

    /// Release the bytes only after domain authorization and the corresponding disclosure audit gate.
    func download(
        id: UUID, ownerID: UUID, purpose: ArtifactReference.Purpose, expected: (key: String, digest: String), scope: ArtifactScope? = nil
    ) async throws -> Data {
        let reference = try await retainedReference(id: id, ownerID: ownerID, purpose: purpose, expected: expected, scope: scope)
        try Task.checkCancellation()
        return try Self.verified(try await storage.download(key: reference.key, maximumBytes: reference.byteCount), reference)
    }

    /// Revalidates a prefetched publication and holds its custody stable until capture commits.
    func checkPublication(_ bytes: Data, id: UUID, expected: (key: String, digest: String), custody: StudyArtifactScope) async throws -> Data {
        guard database.inTransaction else { throw Failure.transactionRequired }
        guard let sql = database as? any SQLDatabase else { throw Failure.unsupportedDatabase }
        if sql.dialect.name == "postgresql" {
            // SQLite's capture transaction already holds its writer lock.
            _ = try await sql.raw("SELECT id FROM stored_artifacts WHERE id = \(bind: id) FOR SHARE").first()
        }
        let reference = try await retainedReference(
            id: id, ownerID: custody.studyID, purpose: .publication, expected: expected, scope: .study(custody)
        )
        return try Self.verified(bytes, reference)
    }

    private func retainedReference(
        id: UUID, ownerID: UUID, purpose: ArtifactReference.Purpose, expected: (key: String, digest: String), scope: ArtifactScope?
    ) async throws -> ArtifactReference {
        guard purpose != .recording else { throw ServerError.badRequest("Recording artifacts require authorized file transfer") }
        guard let record = try await StoredArtifact.find(id, on: database), record.state == .retained,
              record.ownerID == ownerID, record.purpose == purpose, record.digest == expected.digest,
              (1...purpose.maximumBytes).contains(record.byteCount) else {
            throw ServerError.internalServerError("Accepted artifact metadata is unavailable")
        }
        let reference = try record.reference()
        if let scope, reference.scope != scope { throw ServerError.forbidden }
        guard reference.key == expected.key else { throw ServerError.internalServerError("Accepted artifact locator does not match") }
        return reference
    }
}
