//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// One adoption timeline for collection planning and exact-output admission.
enum ConsentCollectionTimeline {
    struct Acceptance: Sendable {
        let consentID: UUID
        let publicationID: UUID
        let revision: Int
        let stateVersion: Int64
        let acceptedAt: Date
        var collectionScope: AcceptedCollectionScope?
    }

    struct Window: Sendable {
        let acceptance: Acceptance
        let end: Date?
    }

    static let maximumAcceptances = 1024
    static let inconsistent = ServerError.forbidden("Consent history is inconsistent")

    /// Caller holds the enrollment lock until it finishes using this snapshot.
    static func load(enrollment: Enrollment, on database: any Database, asOf: Date) async throws -> [Window] {
        let records = try await records(of: [enrollment.requireID()], limit: maximumAcceptances + 1, on: database)
        return try windows(records, of: enrollment, asOf: asOf)
    }

    /// Reads the histories of several enrollments with one statement, under the same condition.
    static func load(enrollments: [Enrollment], on database: any Database, asOf: Date) async throws -> [UUID: [Window]] {
        let limit = enrollments.count * (maximumAcceptances + 1)
        let records = try await records(of: enrollments.map { try $0.requireID() }, limit: limit, on: database)
        let histories = Dictionary(grouping: records, by: \.$enrollment.id)
        return try Dictionary(uniqueKeysWithValues: enrollments.map { enrollment in
            let id = try enrollment.requireID()
            return try (id, windows(histories[id] ?? [], of: enrollment, asOf: asOf))
        })
    }

    private static func records(of enrollments: [UUID], limit: Int, on database: any Database) async throws -> [EnrollmentConsent] {
        guard database.inTransaction else { throw ServerError.unexpectedError }
        return try await EnrollmentConsent.query(on: database)
            .filter(\.$enrollment.$id ~~ enrollments)
            .field(\.$id)
            .field(\.$enrollment.$id)
            .field(\.$revision)
            .field(\.$acceptedEnrollmentVersion)
            .field(\.$createdAt)
            .field(\.$presentationProof)
            .field(\.$collectionScope)
            .sort(\.$acceptedEnrollmentVersion, .ascending)
            .range(..<limit)
            .all()
    }

    private static func windows(_ records: [EnrollmentConsent], of enrollment: Enrollment, asOf: Date) throws -> [Window] {
        let acceptances = try records.map { record in
            guard let acceptedAt = record.createdAt else { throw inconsistent }
            return Acceptance(
                consentID: try record.requireID(),
                publicationID: record.presentationProof.presentationID,
                revision: record.revision,
                stateVersion: record.acceptedEnrollmentVersion,
                acceptedAt: acceptedAt,
                collectionScope: record.collectionScope
            )
        }
        return try windows(
            acceptances, currentRevision: enrollment.currentRevision, stateVersion: enrollment.stateVersion, asOf: asOf, endsAt: enrollment.endsAt
        )
    }

    /// Refuses the whole history when it is inconsistent or accepted more than ``TaskResultEvidence/clockTolerance`` after `asOf`.
    /// Defers the request for an acceptance within that tolerance, so no caller uses a consent before its time.
    /// Each window ends no later than the enrollment's `endsAt`, which must follow every acceptance.
    static func windows(
        _ history: [Acceptance], currentRevision: Int, stateVersion: Int64, asOf: Date, endsAt: Date? = nil
    ) throws -> [Window] {
        guard history.count <= maximumAcceptances, asOf.timeIntervalSinceReferenceDate.isFinite,
              currentRevision > 0, stateVersion > 0, endsAt.map(CollectionMeasurementWindow.valid) ?? true else { throw inconsistent }
        guard let last = history.last else {
            return []
        }
        guard last.revision == currentRevision, last.stateVersion <= stateVersion,
              endsAt.map({ end in history.allSatisfy { $0.acceptedAt < end } }) ?? true else { throw inconsistent }
        let latest = asOf.addingTimeInterval(TaskResultEvidence.clockTolerance)
        var previousTime: Date?
        var previousVersion: Int64 = 0
        var previousRevision = 0
        var ids: Set<UUID> = []
        for record in history {
            guard record.acceptedAt.timeIntervalSinceReferenceDate.isFinite, record.acceptedAt <= latest,
                  previousTime.map({ record.acceptedAt >= $0 }) ?? true,
                  record.stateVersion > previousVersion, record.revision > previousRevision,
                  ids.insert(record.consentID).inserted else { throw inconsistent }
            previousTime = record.acceptedAt
            previousVersion = record.stateVersion
            previousRevision = record.revision
        }
        guard last.acceptedAt <= asOf else {
            // Another replica's clock can run ahead of this one, and on this replica a consent can commit after the
            // caller read its clock and before it held the enrollment lock.
            throw ServerError.deferred(
                until: last.acceptedAt,
                asOf: asOf,
                title: "Consent Time Not Reached",
                detail: "Retry when server time reaches the recorded consent time"
            )
        }
        return history.indices.map { index in
            let next = index + 1 < history.count ? history[index + 1].acceptedAt : nil
            return Window(acceptance: history[index], end: [next, endsAt].compactMap { $0 }.min())
        }
    }
}
