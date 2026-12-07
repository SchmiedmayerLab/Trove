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
import SQLKit
import TroveAPITypes


/// One omitted source record: its identity, stream, measured interval and registered reasons, never its content.
struct CollectionOmissionEntry: Sendable, Equatable {
    enum Kind: String, Sendable, Codable {
        case recordRefused = "record-refused"
        case fieldsOmitted = "fields-omitted"
    }

    struct Reason: Sendable, Hashable, Codable {
        let code: String
        let location: String
    }

    let omissionID: UUID
    let kind: Kind
    let profile: String
    let sourceTypeIdentifier: String
    let recordSystem: String
    let recordValue: String
    let effectiveStart: Date
    let effectiveEnd: Date?
    let reasons: [Reason]
    let consentIDs: [UUID]

    /// The retained content an omission ID is bound to; targets are authorized separately and may be added later.
    var contentSHA256: String {
        get throws {
            struct Content: Encodable {
                let kind: String
                let profile: String
                let sourceTypeIdentifier: String
                let recordSystem: String
                let recordValue: String
                let effectiveStart: String
                let effectiveEnd: String?
                let reasons: [Reason]
            }
            let codec = TroveDateTranscoder()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(Content(
                kind: kind.rawValue,
                profile: profile,
                sourceTypeIdentifier: sourceTypeIdentifier,
                recordSystem: recordSystem,
                recordValue: recordValue,
                effectiveStart: codec.encode(effectiveStart),
                effectiveEnd: effectiveEnd.map { try codec.encode($0) },
                reasons: reasons
            ))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    var timeBasis: CollectionTimeBasis {
        .required(profile: profile, sourceTypeIdentifier: sourceTypeIdentifier)
    }

    init(
        omissionID: UUID,
        kind: Kind,
        profile: String,
        sourceTypeIdentifier: String,
        recordSystem: String,
        recordValue: String,
        effectiveStart: Date,
        effectiveEnd: Date?,
        reasons: [Reason],
        consentIDs: [UUID]
    ) throws {
        guard (1...512).contains(profile.utf8.count), (1...512).contains(sourceTypeIdentifier.utf8.count),
              (1...1024).contains(recordSystem.utf8.count), (1...256).contains(recordValue.utf8.count),
              (1...129).contains(reasons.count), Set(reasons).count == reasons.count,
              reasons.allSatisfy({
                  (1...128).contains($0.code.utf8.count) && Self.isRegisteredCode($0.code) && (1...256).contains($0.location.utf8.count)
              }),
              (1...16).contains(consentIDs.count), Set(consentIDs).count == consentIDs.count,
              CollectionMeasurementWindow.valid(effectiveStart),
              effectiveEnd.map({ $0 >= effectiveStart && CollectionMeasurementWindow.valid($0) }) ?? true else {
            throw ServerError.badRequest("Unsupported omission entry")
        }
        self.omissionID = omissionID
        self.kind = kind
        self.profile = profile
        self.sourceTypeIdentifier = sourceTypeIdentifier
        self.recordSystem = recordSystem
        self.recordValue = recordValue
        self.effectiveStart = effectiveStart
        self.effectiveEnd = effectiveEnd
        self.reasons = reasons
        self.consentIDs = consentIDs
    }

    static func isRegisteredCode(_ code: String) -> Bool {
        code.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { word in
                !word.isEmpty && word.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
            }
        }
    }

    /// The same omission under another identity.
    func identified(by id: UUID) throws -> Self {
        try .init(
            omissionID: id,
            kind: kind,
            profile: profile,
            sourceTypeIdentifier: sourceTypeIdentifier,
            recordSystem: recordSystem,
            recordValue: recordValue,
            effectiveStart: effectiveStart,
            effectiveEnd: effectiveEnd,
            reasons: reasons,
            consentIDs: consentIDs
        )
    }
}


struct CollectionOmissionReceipt: Sendable, Equatable {
    let omissionID: UUID
    let sourceID: UUID
    let receivedAt: Date
    let retainedConsentIDs: Set<UUID>
    let closedConsentIDs: Set<UUID>
}


/// Retains omissions inside the caller's source-owner transaction. Each target is authorized as a record output would be.
struct CollectionOmissionStore: Sendable {
    enum Outcome: Sendable {
        case retained(CollectionOmissionReceipt)
        case allTargetsClosed
    }

    private struct StoredReceipt {
        let id: UUID
        let receivedAt: Date
        let consentIDs: Set<UUID>
    }

    let database: any Database
    let source: SourceBinding
    let auditContext: AuditEvent.Context
    let providerConnection: ProviderConnection?

    private var providerRegistrationID: UUID? { providerConnection?.registrationID }

    func retain(_ entry: CollectionOmissionEntry, receivedAt: Date = Date()) async throws -> Outcome {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        try validateOrigin()
        let digest = try entry.contentSHA256
        if providerConnection == nil {
            if let receipt = try await replayRetainedNative(entry, digest: digest, on: sql) {
                return .retained(receipt)
            }
            try entry.validateNativeSource(source)
            try entry.validateNativeIdentity(sourceID: source.id)
        }
        let existing = try await existingReceipt(for: entry, digest: digest, on: sql)
        let id = existing?.id ?? UUID()
        let retained = existing?.consentIDs ?? []
        let added = entry.consentIDs.filter { !retained.contains($0) }
        let candidates = try await authorities(for: added, entry: entry, at: receivedAt)
        let authorities = try await excludingClosedStudies(candidates)
        let admitted = Set(authorities.map(\.consentID))
        let closed = Set(added).subtracting(admitted)
        let retainedTargets = retained.intersection(entry.consentIDs).union(admitted)
        // An authorized closure refusal is recorded before returning; no empty receipt may be created.
        guard !retainedTargets.isEmpty else {
            return .allTargetsClosed
        }
        let originalTime: Date
        if let existing {
            originalTime = existing.receivedAt
        } else {
            originalTime = try await insert(entry, id: id, digest: digest, receivedAt: receivedAt, on: sql)
        }
        try await insertTargets(authorities, omissionID: id, acceptedAt: receivedAt, on: sql)
        if !authorities.isEmpty {
            try await AuditRepository.recordMutation(.init(
                context: auditContext,
                action: .collectionOmissionAccepted,
                scope: .participantSource(participantID: source.participantID, sourceBindingID: source.id),
                target: .init(id: id, version: String(retained.count + authorities.count))
            ), on: database)
        }
        return .retained(.init(
            omissionID: entry.omissionID,
            sourceID: source.id,
            receivedAt: originalTime,
            retainedConsentIDs: retainedTargets,
            closedConsentIDs: closed
        ))
    }

    /// Native callers have locked the source owner and verified the active installation in this transaction.
    /// Return an exact receipt without applying current admission rules to targets already accepted.
    private func replayRetainedNative(
        _ entry: CollectionOmissionEntry, digest: String, on sql: any SQLDatabase
    ) async throws -> CollectionOmissionReceipt? {
        let row = try await sql.raw("""
            SELECT id, received_at FROM collection_omissions
            WHERE source_id = \(bind: source.id) AND provider_connection_id IS NULL
                AND omission_id = \(bind: entry.omissionID) AND content_sha256 = \(bind: digest)
            """)
            .first()
        guard let row else {
            return nil
        }
        let receipt = try await storedReceipt(row, on: sql)
        let requested = Set(entry.consentIDs)
        guard requested.isSubset(of: receipt.consentIDs) else {
            return nil
        }
        try entry.validateNativeIdentity(sourceID: source.id)
        return .init(
            omissionID: entry.omissionID,
            sourceID: source.id,
            receivedAt: receipt.receivedAt,
            retainedConsentIDs: requested,
            closedConsentIDs: []
        )
    }

    private func existingReceipt(
        for entry: CollectionOmissionEntry, digest: String, on sql: any SQLDatabase
    ) async throws -> StoredReceipt? {
        let row = try await sql.raw("""
            SELECT o.id, o.content_sha256, o.received_at, c.account_pseudonym
            FROM collection_omissions o
            LEFT JOIN provider_connections c ON c.id = o.provider_connection_id
            WHERE o.source_id = \(bind: source.id) AND o.omission_id = \(bind: entry.omissionID)
            """)
            .first()
        guard let row else {
            guard providerConnection == nil else {
                return nil
            }
            return try await recoverNativeReceipt(version: entry.omissionUUIDVersion, digest: digest, on: sql)
        }
        guard try row.decode(column: "account_pseudonym", as: UUID?.self) == providerConnection?.accountPseudonym else {
            throw ProviderFailure.fenced
        }
        guard try row.decode(column: "content_sha256", as: String.self) == digest else {
            throw ServerError.conflict("Omission identity is bound to other content")
        }
        return try await storedReceipt(row, on: sql)
    }

    /// The participant lock serializes this lookup and any new row for the same source.
    private func recoverNativeReceipt(version: UInt8, digest: String, on sql: any SQLDatabase) async throws -> StoredReceipt? {
        let rows = try await sql.raw("""
            SELECT id, omission_id, received_at FROM collection_omissions
            WHERE source_id = \(bind: source.id) AND provider_connection_id IS NULL AND content_sha256 = \(bind: digest)
            LIMIT 2
            """)
            .all()
        guard let row = rows.first else {
            return nil
        }
        // An unbound random ID could be reused for different bytes. Keep its queue entry and the existing row intact.
        let matchedID = try row.decode(column: "omission_id", as: UUID.self).uuid
        guard version == 8, rows.count == 1, matchedID.6 >> 4 == 4, matchedID.8 & 0xc0 == 0x80 else {
            throw ServerError.conflict("Native omission evidence already has another identity")
        }
        return try await storedReceipt(row, on: sql)
    }

    private func storedReceipt(_ row: any SQLRow, on sql: any SQLDatabase) async throws -> StoredReceipt {
        let id = try row.decode(column: "id", as: UUID.self)
        let receivedAt = try row.decode(column: "received_at", as: Date.self)
        let targets = try await sql.raw("SELECT consent_id FROM collection_omission_targets WHERE omission_id = \(bind: id)").all()
        let consentIDs = try Set(targets.map { try $0.decode(column: "consent_id", as: UUID.self) })
        return StoredReceipt(id: id, receivedAt: receivedAt, consentIDs: consentIDs)
    }

    private func validateOrigin() throws {
        if let providerConnection {
            guard source.kind == .serverWorker, providerConnection.participantID == source.participantID,
                  providerConnection.sourceID == source.id else { throw ProviderFailure.fenced }
        } else {
            guard source.kind == .participantApp else { throw ProviderFailure.fenced }
        }
    }

    private func insertTargets(
        _ authorities: [Authority], omissionID: UUID, acceptedAt: Date, on sql: any SQLDatabase
    ) async throws {
        guard !authorities.isEmpty else {
            return
        }
        try await lockAdmissionOrder(for: authorities, on: sql)
        for authority in authorities {
            let previous = CreateCollectionOmissions.latestAdmission(study: "\(bind: authority.studyID)")
            try await sql.raw("""
                INSERT INTO collection_omission_targets (omission_id, consent_id, enrollment_id, study_id, participant_id,
                    publication_id, revision, accepted_at, admission_ordinal)
                VALUES (\(bind: omissionID), \(bind: authority.consentID), \(bind: authority.enrollmentID), \(bind: authority.studyID),
                    \(bind: source.participantID), \(bind: authority.publicationID), \(bind: authority.revision), \(bind: acceptedAt), (\(previous)) + 1)
                """)
                .run()
        }
    }

    private func lockAdmissionOrder(for authorities: [Authority], on sql: any SQLDatabase) async throws {
        guard sql.dialect.name != "sqlite" else {
            return
        }
        let studies: Set<UUID>
        if source.kind == .serverWorker {
            // A provider page may retain several subsets in one transaction. Its participant fence
            // keeps the set stable. Take the entire set in order before any append.
            let rows = try await sql.raw("""
                SELECT DISTINCT study_id FROM enrollments WHERE participant_id = \(bind: source.participantID)
                """)
                .all()
            studies = try Set(rows.map { try $0.decode(column: "study_id", as: UUID.self) })
        } else {
            studies = Set(authorities.map(\.studyID))
        }
        for study in studies.sorted(by: { $0.uuidString < $1.uuidString }) {
            let lock = CreateCollectionOmissions.admissionOrderLock(study: "\(bind: study)")
            try await sql.raw("SELECT \(lock)").run()
        }
    }

    /// Fences each target's lifecycle until the admission and any refusal audit commit together.
    private func excludingClosedStudies(_ authorities: [Authority]) async throws -> [Authority] {
        var closed: Set<UUID> = []
        for studyID in Set(authorities.map(\.studyID)).sorted(by: { $0.uuidString < $1.uuidString })
        where !(try await StudyLifecycle.current(studyID: studyID, on: database, requireStored: true).collectsData) {
            closed.insert(studyID)
        }
        // Provider staging and checkpoint movement must abort if a dispatch demand lost collection scope.
        if !closed.isEmpty, providerRegistrationID != nil { throw ProviderFailure.scopeLost }
        for authority in authorities where closed.contains(authority.studyID) {
            guard let study = try await Study.find(authority.studyID, on: database) else { throw ServerError.unexpectedError }
            try await AuditRepository.recordMutation(.init(
                context: auditContext,
                action: .studyDataRefused,
                scope: .study(studyID: authority.studyID, groupID: study.$group.id),
                target: .init(id: authority.consentID, version: String(authority.revision))
            ), on: database)
        }
        return authorities.filter { !closed.contains($0.studyID) }
    }

    private func insert(
        _ entry: CollectionOmissionEntry, id: UUID, digest: String, receivedAt: Date, on sql: any SQLDatabase
    ) async throws -> Date {
        let row = try await sql.raw("""
            INSERT INTO collection_omissions (id, source_id, participant_id, omission_id, kind, profile, source_type_identifier,
                record_system, record_value, effective_start, effective_end, content_sha256, received_at, provider_connection_id)
            VALUES (\(bind: id), \(bind: source.id), \(bind: source.participantID), \(bind: entry.omissionID), \(bind: entry.kind.rawValue),
                \(bind: entry.profile), \(bind: entry.sourceTypeIdentifier), \(bind: entry.recordSystem), \(bind: entry.recordValue),
                \(bind: entry.effectiveStart), \(bind: entry.effectiveEnd), \(bind: digest), \(bind: receivedAt), \(bind: providerConnection?.id))
            RETURNING received_at
            """)
            .first()
        guard let row else { throw ServerError.unexpectedError }
        let storedReceiptTime = try row.decode(column: "received_at", as: Date.self)
        for (ordinal, reason) in entry.reasons.enumerated() {
            try await sql.raw("""
                INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
                VALUES (\(bind: id), \(bind: ordinal), \(bind: reason.code), \(bind: reason.location))
                """)
                .run()
        }
        return storedReceiptTime
    }
}


extension CollectionOmissionStore {
    struct Authority: Sendable {
        let consentID: UUID
        let enrollmentID: UUID
        let studyID: UUID
        let publicationID: UUID
        let revision: Int
    }

    /// The same consent, enrollment, publication and window rules a record output needs, without reading its content.
    private func authorities(for consentIDs: [UUID], entry: CollectionOmissionEntry, at receivedAt: Date) async throws -> [Authority] {
        let consents = try await consentEnrollments(for: consentIDs)
        let repository = ConsentRepository(database: database)
        var enrollments: [UUID: Enrollment] = [:]
        var timelines: [UUID: [ConsentCollectionTimeline.Window]] = [:]
        for id in Set(consents.map(\.1)).sorted(by: { $0.uuidString < $1.uuidString }) {
            let enrollment = try await repository.lockEnrollment(id: id, on: database)
            enrollments[id] = enrollment
            timelines[id] = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: receivedAt)
        }
        let bounds = try ClinicalMeasurementBounds(start: entry.effectiveStart, end: entry.effectiveEnd)
        return try await consents.asyncMap { consentID, enrollmentID in
            guard let enrollment = enrollments[enrollmentID], enrollment.$participant.id == source.participantID, enrollment.withdrawnAt == nil,
                  let window = timelines[enrollmentID]?.first(where: { $0.acceptance.consentID == consentID }) else {
                throw ServerError.forbidden("Enrollment or exact consent is unavailable for collection")
            }
            let acceptance = window.acceptance
            guard let publication = try await PublishedStudy.find(acceptance.publicationID, on: database),
                  publication.$study.id == enrollment.$study.id, publication.revision == acceptance.revision else {
                throw ServerError.forbidden("Exact reviewed publication is required for study data")
            }
            guard try bounds.ends(onOrBefore: receivedAt),
                  publication.collectionPolicy.permits(
                      studyID: enrollment.$study.id,
                      revision: acceptance.revision,
                      profile: entry.profile,
                      sourceKind: source.kind,
                      effectiveAt: entry.effectiveStart,
                      consentAcceptedAt: acceptance.acceptedAt,
                      effectiveEnd: entry.effectiveEnd,
                      preciseBounds: bounds,
                      scope: acceptance.collectionScope,
                      adoptionEnd: window.end,
                      requiresWorkoutRoute: providerConnection == nil && entry.requiresWorkoutRoute,
                      providerRegistrationID: providerRegistrationID,
                      sourceTypeIdentifier: entry.sourceTypeIdentifier,
                      timeBasis: entry.timeBasis
                  ) else {
                throw ServerError.forbidden("Omitted record is outside the exact consent's collection interval")
            }
            return Authority(
                consentID: consentID,
                enrollmentID: try enrollment.requireID(),
                studyID: enrollment.$study.id,
                publicationID: try publication.requireID(),
                revision: acceptance.revision
            )
        }
    }

    /// Pairs each consent with its enrollment; a consent outside the source's participant is not found.
    private func consentEnrollments(for consentIDs: [UUID]) async throws -> [(UUID, UUID)] {
        var consents: [(UUID, UUID)] = []
        for consentID in consentIDs {
            let consent = try await EnrollmentConsent.query(on: database)
                .filter(\.$id == consentID)
                .field(\.$id)
                .field(\.$enrollment.$id)
                .first()
            guard let consent, let enrollment = try await Enrollment.find(consent.$enrollment.id, on: database),
                  enrollment.$participant.id == source.participantID else {
                throw ServerError.notFound("Consent target not found")
            }
            consents.append((consentID, consent.$enrollment.id))
        }
        return consents
    }
}


extension Sequence {
    fileprivate func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
