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


extension StudyDataQuery {
    /// Resolves a study-scoped grant using the same eligibility rules as page selection.
    /// The resulting candidate must still be fenced before storage access or disclosure.
    func recording(grantID: UUID, studyID: UUID, versions: Versions) async throws -> Page {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let eligible = Self.eligibleOutputs(studyID: studyID, versions: versions, on: sql)
        let rows = try await sql.raw("""
            WITH eligible AS (\(eligible))
            SELECT e.* FROM eligible e
            JOIN study_data_grants g ON g.node_id = e.node_id AND g.enrollment_id = e.enrollment_id
            JOIN clinical_recording_attachments a ON a.node_id = e.node_id
            WHERE g.id = \(bind: grantID) AND g.study_id = \(bind: studyID)
            """)
            .all()
        guard rows.count == 1, let row = rows.first else { throw ServerError.notFound("Study recording not found") }
        return try .init(outputs: [Output(row: row)], nextBefore: nil)
    }
}


extension StudyDataQuery {
    /// Facts that decide whether a grant's consent window selects a batch's rows, loaded once per authorization pass.
    /// Each kind keeps at most `capacity` entries so a pass over a large study stays bounded.
    final class RowSelectionAuthorities {
        private struct Timeline {
            let study: UUID
            let windows: [ConsentCollectionTimeline.Window]
        }

        /// A timeline holds at most 1,024 acceptances, so 128 timelines keep the cache small.
        private static let capacity = 128

        private var timelines: [UUID: Timeline?] = [:]
        private var publications: [UUID: PublishedStudy?] = [:]
        private var sources: [UUID: SourceBinding?] = [:]

        private static func cached<Value>(
            _ id: UUID, in cache: inout [UUID: Value?], load: () async throws -> Value?
        ) async throws -> Value? {
            if let value = cache[id] {
                return value
            }
            if cache.count >= capacity { cache.removeAll(keepingCapacity: true) }
            let value = try await load()
            cache[id] = value
            return value
        }

        fileprivate func window(for grant: StudyDataFence.Grant, studyID: UUID, on database: any Database) async throws
            -> ConsentCollectionTimeline.Window? {
            let timeline = try await Self.cached(grant.enrollmentID, in: &timelines) {
                guard let enrollment = try await Enrollment.find(grant.enrollmentID, on: database), enrollment.$study.id == studyID else {
                    return nil
                }
                let windows = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: Date())
                return Timeline(study: enrollment.$study.id, windows: windows)
            }
            guard let timeline, timeline.study == studyID else {
                return nil
            }
            return timeline.windows.first { $0.acceptance.consentID == grant.consentID }
        }

        fileprivate func publication(_ id: UUID, on database: any Database) async throws -> PublishedStudy? {
            try await Self.cached(id, in: &publications) { try await PublishedStudy.find(id, on: database) }
        }

        fileprivate func source(_ id: UUID, on sql: any SQLDatabase) async throws -> SourceBinding? {
            try await Self.cached(id, in: &sources) {
                try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: id)").first().map(SourceBinding.init(row:))
            }
        }
    }

    /// Proves again, before a study view or any recording byte is prepared, that the grant's exact consent
    /// window selects every row of a query-created batch. This covers the recording and the summary derived
    /// from it. A grant without this proof discloses nothing; page export and recording download share this rule.
    /// The caller holds the lock on the grant's enrollment, through ``fence(_:studyID:versions:tasks:subjectOwners:)``
    /// or the owner locks of an export.
    func requireEveryRowSelected(
        _ event: ValidatedExchangeEvent,
        output: Output,
        grant: StudyDataFence.Grant,
        studyID: UUID,
        otherwise unavailable: ServerError,
        authorities: RowSelectionAuthorities = .init()
    ) async throws {
        guard database.inTransaction else { throw AuditError.transactionRequired }
        guard let facts = event.collectionOutputs.first(where: { $0.fullURL == output.fullURL }), !facts.lacksRowEvidence else {
            throw unavailable
        }
        guard facts.rowExtent != nil else {
            return
        }
        guard let profile = facts.collectionProfile, let sql = database as? any SQLDatabase,
              let publication = try await authorities.publication(grant.publicationID, on: database),
              publication.$study.id == studyID, publication.revision == grant.revision,
              let interval = try await authorities.window(for: grant, studyID: studyID, on: database),
              let source = try await authorities.source(output.sourceID, on: sql),
              publication.collectionPolicy.permits(
                  studyID: studyID,
                  revision: grant.revision,
                  profile: profile,
                  sourceKind: source.kind,
                  effectiveAt: facts.effectiveAt,
                  consentAcceptedAt: interval.acceptance.acceptedAt,
                  effectiveEnd: facts.effectiveEnd,
                  preciseBounds: facts.measurementBounds,
                  scope: interval.acceptance.collectionScope,
                  adoptionEnd: interval.end,
                  providerRegistrationID: source.providerRegistrationID,
                  sourceTypeIdentifier: facts.sourceTypeIdentifier,
                  timeBasis: facts.timeBasis,
                  rowExtent: facts.rowExtent
              ) else { throw unavailable }
    }
}
