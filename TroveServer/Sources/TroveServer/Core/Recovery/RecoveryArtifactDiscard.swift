// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


struct RecoveryArtifactDiscardEffect: Codable, Equatable, Sendable {
    let predecessor: StoredArtifact.State
    let effectiveAtMicroseconds: Int64
    let auditID: UUID

    var timestamp: SQLQueryString {
        """
        (TIMESTAMPTZ 'epoch' + \(bind: effectiveAtMicroseconds / 1_000_000)::bigint * INTERVAL '1 second'
            + \(bind: effectiveAtMicroseconds % 1_000_000)::bigint * INTERVAL '1 microsecond')
        """
    }

    func validate() throws {
        guard predecessor == .staging || predecessor == .ready,
              effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000 else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


/// The storage locator is derived from the immutable artifact identity. No object content enters the journal.
struct RecoveryArtifactDiscard: Codable, Equatable, Sendable {
    let artifactID: UUID
    let ownerID: UUID
    let purpose: ArtifactReference.Purpose
    let scope: RecoveryScopeID
    let enrollmentParticipantID: UUID?
    let declarationID: UUID?

    var scopes: RecoveryJournalScopes {
        var ancestors = scope.ancestors
        if case let .studyArtifact(team, study, _) = scope, let participant = enrollmentParticipantID {
            ancestors.insert(.enrollment(team: team, study: study, participant: participant, enrollment: ownerID))
        }
        return .init(read: Array(ancestors), write: [scope])
    }

    var artifactScope: ArtifactScope {
        get throws {
            switch scope {
            case let .studyArtifact(team, study, _): return .study(.init(studyID: study, groupID: team))
            case let .sourceArtifact(participant, source, _): return .participantSource(.init(participantID: participant, sourceBindingID: source))
            default: throw RecoveryJournalError.invalidRecord
            }
        }
    }

    static func noReferences(qualified: Bool) -> SQLQueryString {
        let consents: SQLQueryString = qualified ? "public.enrollment_consents" : "enrollment_consents"
        let publications: SQLQueryString = qualified ? "public.published_studies" : "published_studies"
        let attachments: SQLQueryString = qualified ? "public.clinical_recording_attachments" : "clinical_recording_attachments"
        let completions: SQLQueryString = qualified ? "public.task_completions" : "task_completions"
        return """
            NOT EXISTS (SELECT 1 FROM \(consents) WHERE artifact_id = stored_artifacts.id)
            AND NOT EXISTS (SELECT 1 FROM \(publications) WHERE artifact_id = stored_artifacts.id)
            AND NOT EXISTS (SELECT 1 FROM \(attachments) WHERE artifact_id = stored_artifacts.id)
            AND NOT EXISTS (SELECT 1 FROM \(completions) WHERE response_artifact_id = stored_artifacts.id)
            """
    }

    static func capture(_ reference: ArtifactReference, declarationID: UUID?, on database: any Database) async throws -> Self {
        let scope: RecoveryScopeID
        var enrollmentParticipant: UUID?
        switch reference.scope {
        case .study(let owner):
            guard let team = owner.groupID else { throw RecoveryGateError.missingTarget }
            scope = .studyArtifact(team: team, study: owner.studyID, artifact: reference.id)
            if reference.purpose != .publication {
                guard let sql = database as? any SQLDatabase,
                      let participant = try await sql.raw("""
                        SELECT participant_id FROM public.enrollments WHERE id = \(bind: reference.ownerID) AND study_id = \(bind: owner.studyID)
                        """)
                        .first(decodingColumn: "participant_id", as: UUID.self) else { throw RecoveryGateError.missingTarget }
                enrollmentParticipant = participant
            }
        case .participantSource(let owner):
            scope = .sourceArtifact(participant: owner.participantID, source: owner.sourceBindingID, artifact: reference.id)
        }
        let request = Self(
            artifactID: reference.id,
            ownerID: reference.ownerID,
            purpose: reference.purpose,
            scope: scope,
            enrollmentParticipantID: enrollmentParticipant,
            declarationID: declarationID
        )
        try request.validate()
        return request
    }

    func validate() throws {
        switch scope {
        case let .studyArtifact(_, study, id):
            guard id == artifactID, declarationID == nil, purpose != .recording,
                  purpose == .publication ? ownerID == study && enrollmentParticipantID == nil : enrollmentParticipantID != nil else {
                throw RecoveryJournalError.invalidRecord
            }
        case let .sourceArtifact(participant, _, id):
            guard id == artifactID, purpose == .recording, ownerID == participant, enrollmentParticipantID == nil else {
                throw RecoveryJournalError.invalidRecord
            }
        default: throw RecoveryJournalError.invalidRecord
        }
    }

    func matches(_ reference: ArtifactReference) throws -> Bool {
        try reference.id == artifactID && reference.ownerID == ownerID && reference.purpose == purpose && reference.scope == artifactScope
    }

    /// Reuse the native custody gates and lock the registry row before evaluating references with a fresh statement.
    func lockedArtifact(on transaction: any Database) async throws -> StoredArtifact? {
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction else { throw RecoveryGateError.unsupportedDatabase }
        try await sql.raw("SET LOCAL row_security = off").run()
        guard let row = try await sql.raw("""
            SELECT id, owner_id, purpose, digest, byte_count, study_id, group_id, participant_id, source_binding_id,
                state, expires_at, cleanup_after, last_deleted_at FROM public.stored_artifacts WHERE id = \(bind: artifactID) FOR UPDATE
            """)
            .first() else {
                return nil
            }
        let artifact = StoredArtifact()
        artifact.id = try row.decode(column: "id", as: UUID.self)
        artifact.ownerID = try row.decode(column: "owner_id", as: UUID.self)
        artifact.purpose = try row.decode(column: "purpose", as: ArtifactReference.Purpose.self)
        artifact.digest = try row.decode(column: "digest", as: String.self)
        artifact.byteCount = try row.decode(column: "byte_count", as: Int.self)
        artifact.studyID = try row.decode(column: "study_id", as: UUID?.self)
        artifact.groupID = try row.decode(column: "group_id", as: UUID?.self)
        artifact.participantID = try row.decode(column: "participant_id", as: UUID?.self)
        artifact.sourceBindingID = try row.decode(column: "source_binding_id", as: UUID?.self)
        artifact.state = try row.decode(column: "state", as: StoredArtifact.State.self)
        artifact.expiresAt = try row.decode(column: "expires_at", as: Date.self)
        artifact.cleanupAfter = try row.decode(column: "cleanup_after", as: Date?.self)
        artifact.lastDeletedAt = try row.decode(column: "last_deleted_at", as: Date?.self)
        let reference = try artifact.reference()
        guard try matches(reference), try await Self.capture(reference, declarationID: declarationID, on: transaction) == self else {
            throw RecoveryGateError.mismatch
        }
        return artifact
    }

    func requireUnreferenced(at cutoff: SQLQueryString, on sql: any SQLDatabase) async throws {
        // Check even when the registry row was absent at the restored point.
        guard try await sql.raw("""
            SELECT 1 WHERE NOT EXISTS (SELECT FROM public.enrollment_consents WHERE artifact_id = \(bind: artifactID))
                AND NOT EXISTS (SELECT FROM public.published_studies WHERE artifact_id = \(bind: artifactID))
                AND NOT EXISTS (SELECT FROM public.clinical_recording_attachments WHERE artifact_id = \(bind: artifactID))
                AND NOT EXISTS (SELECT FROM public.task_completions WHERE response_artifact_id = \(bind: artifactID))
                AND NOT EXISTS (SELECT FROM public.recording_transfer_receipts WHERE artifact_id = \(bind: artifactID)
                    AND (\(bind: declarationID != nil || purpose != .recording) OR expires_at > \(cutoff)))
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    func requireAttempt(on sql: any SQLDatabase) async throws {
        guard let declarationID else {
            return
        }
        guard case .sourceArtifact(_, let source, _) = scope,
              try await sql.raw("""
                SELECT 1 FROM public.recording_transfer_attempts a JOIN public.recording_transfers t ON t.id = a.transfer_row_id
                WHERE a.artifact_id = \(bind: artifactID) AND t.id = \(bind: declarationID) AND t.source_id = \(bind: source)
                """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
