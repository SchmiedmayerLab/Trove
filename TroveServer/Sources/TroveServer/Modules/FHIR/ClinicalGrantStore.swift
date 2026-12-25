//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import TroveAPITypes


/// Shared by first admission, a resubmission for further studies and provider attribution inside the source-owner transaction.
struct ClinicalGrantStore: Sendable {
    struct Output: Sendable {
        let fullURL: String
        let profile: String
        var measurementBounds: ClinicalMeasurementBounds

        var effectiveAt: Date { measurementBounds.startDate }
        var effectiveEnd: Date? { measurementBounds.endDate }
        var codeSystem: String?
        var code: String?
        var sourceTypeIdentifier: String?
        /// Verified row extremes of a query-created batch. A window must select every row, not merely overlap.
        var rowExtent: RecordingRowExtent?
        /// A transfer declaration precedes its bytes; clinical admission repeats authorization with verified rows.
        var awaitsContentVerification = false

        /// A query-created recording without verified row evidence can never enter custody or be attributed.
        var lacksRowEvidence: Bool {
            guard rowExtent == nil, !awaitsContentVerification, codeSystem == FHIRRecordingProjection.formatSystem,
                  let format = code.flatMap(RegisteredRecordingFormat.init(rawValue:)) else {
                return false
            }
            return RecordingRowExtent.applies(to: format)
        }

        var timeBasis: CollectionTimeBasis {
            .required(profile: profile, sourceTypeIdentifier: sourceTypeIdentifier)
        }

        var isWorkoutRoute: Bool {
            profile == FHIRRecordingProjection.profile && codeSystem == FHIRRecordingProjection.formatSystem
                && code == FHIRRecordingProjection.routeFormat
        }

        var collectionProfile: String? {
            if profile == FHIRRecordingProjection.profile {
                isWorkoutRoute ? CollectionObservationProfile.workout.rawValue : profile
            } else if profile == FHIRRecordingProjection.clinicalAttachmentProfile {
                // A clinical record's attachment is collected under the record's own requirement.
                CollectionObservationProfile.clinicalDocument.rawValue
            } else {
                profile
            }
        }
    }

    struct Authority: Sendable {
        let studyID: UUID
        let groupID: UUID
        let enrollmentID: UUID
        let consentID: UUID
        let publicationID: UUID
        let revision: Int
        let outputs: Set<String>
        let custody: Set<String>
    }

    let database: any Database
    let source: SourceBinding
    let auditContext: AuditEvent.Context
    let acceptedAt: Date
    let providerRegistrationID: UUID?

    init(database: any Database, source: SourceBinding, context: AuthContext, acceptedAt: Date) {
        self.init(database: database, source: source, auditContext: context.auditContext, acceptedAt: acceptedAt)
    }

    init(
        database: any Database,
        source: SourceBinding,
        auditContext: AuditEvent.Context,
        acceptedAt: Date,
        providerRegistrationID: UUID? = nil
    ) {
        self.database = database
        self.source = source
        self.auditContext = auditContext
        self.acceptedAt = acceptedAt
        self.providerRegistrationID = providerRegistrationID
    }

    /// A check before admission passes `recordsRefusals: false`, because admission records the closed targets itself. When
    /// every target is closed, ``CollectionClosedRefusal`` carries the events in both cases.
    func authorities(
        outputs: [Output], intent: ClinicalEventIntent, requireCustodyCoverage: Bool, recordsRefusals: Bool = true
    ) async throws -> [Authority] {
        guard database.inTransaction else { throw ServerError.unexpectedError }
        guard (source.kind == .serverWorker) == (providerRegistrationID != nil) else { throw ProviderFailure.fenced }
        var records: [(ClinicalEventTarget, EnrollmentConsent)] = []
        for target in intent.targets {
            // Do not read signatures or artifact metadata to resolve a collection target.
            let consent = try await EnrollmentConsent.query(on: database)
                .filter(\.$id == target.consentID)
                .field(\.$id)
                .field(\.$enrollment.$id)
                .first()
            guard let consent,
                  let enrollment = try await Enrollment.find(consent.$enrollment.id, on: database),
                  enrollment.$participant.id == source.participantID else {
                throw ServerError.notFound("Consent target not found")
            }
            records.append((target, consent))
        }
        // Participant was locked first; acquire enrollment locks in one order for both commands.
        let repository = ConsentRepository(database: database)
        var enrollments: [UUID: Enrollment] = [:]
        var timelines: [UUID: [ConsentCollectionTimeline.Window]] = [:]
        for id in Set(records.map { $0.1.$enrollment.id }).sorted(by: { $0.uuidString < $1.uuidString }) {
            let enrollment = try await repository.lockEnrollment(id: id, on: database)
            enrollments[id] = enrollment
            timelines[id] = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: acceptedAt)
        }
        var result: [Authority] = []
        for (target, consent) in records {
            guard let enrollment = enrollments[consent.$enrollment.id],
                  let interval = timelines[consent.$enrollment.id]?.first(where: { $0.acceptance.consentID == target.consentID }) else {
                throw ServerError.forbidden("Exact consent is missing from its enrollment history")
            }
            result.append(try await authority(target: target, interval: interval, enrollment: enrollment, outputs: outputs))
        }
        if requireCustodyCoverage {
            let covered = result.reduce(into: Set<String>()) { $0.formUnion($1.custody) }
            guard covered == Set(outputs.map(\.fullURL)) else {
                throw ServerError.forbidden("Every retained clinical output requires a consented collection purpose")
            }
        }
        let admitted = try await excludingClosedStudies(
            result, outputs: outputs, requireCustodyCoverage: requireCustodyCoverage, recordsRefusals: recordsRefusals
        )
        // Every refusal above is final. Only a record that would be admitted waits for the clock.
        let selected = admitted.reduce(into: Set<String>()) { $0.formUnion($1.outputs) }
        for output in try Self.collected(outputs) where requireCustodyCoverage || selected.contains(output.fullURL) {
            try output.measurementBounds.requireReached(at: acceptedAt)
        }
        return admitted
    }

    /// A closed study's target is refused. The record is admitted exactly when the open targets would admit it alone.
    private func excludingClosedStudies(
        _ result: [Authority], outputs: [Output], requireCustodyCoverage: Bool, recordsRefusals: Bool
    ) async throws -> [Authority] {
        let closed = try await closedStudies(Set(result.map(\.studyID)))
        let refused = result.filter { closed.contains($0.studyID) }
        guard !refused.isEmpty else {
            return result
        }
        let open = result.filter { !closed.contains($0.studyID) }
        let covered = open.reduce(into: Set<String>()) { $0.formUnion($1.custody) }
        guard !open.isEmpty, !requireCustodyCoverage || covered == Set(outputs.map(\.fullURL)) else {
            throw CollectionClosedRefusal.closed(refused.map(refusalEvent), openStudies: !open.isEmpty)
        }
        for authority in refused where recordsRefusals {
            try await AuditRepository.recordMutation(refusalEvent(authority), on: database)
        }
        return open
    }

    /// The targeted studies whose data collection is closed. Holds each state until the admission commits.
    private func closedStudies(_ studies: Set<UUID>) async throws -> Set<UUID> {
        var closed: Set<UUID> = []
        for study in studies.sorted(by: { $0.uuidString < $1.uuidString })
        where !(try await StudyLifecycle.current(studyID: study, on: database).collectsData) {
            closed.insert(study)
        }
        return closed
    }

    /// Records the refused consent and revision; the audit event carries the refusal time.
    private func refusalEvent(_ authority: Authority) -> AuditEvent {
        .init(
            context: auditContext,
            action: .studyDataRefused,
            scope: .study(studyID: authority.studyID, groupID: authority.groupID),
            target: .init(id: authority.consentID, version: String(authority.revision))
        )
    }

    func insert(_ authority: Authority, nodeID: UUID) async throws -> UUID {
        guard let sql = database as? any SQLDatabase, database.inTransaction else { throw ServerError.unexpectedError }
        // A different command may request an already granted exact output. Never duplicate its evidence.
        if let row = try await sql.raw("""
            SELECT id FROM study_data_grants WHERE node_id = \(bind: nodeID) AND consent_id = \(bind: authority.consentID)
            """)
            .first() {
            return try row.decode(column: "id", as: UUID.self)
        }
        let id = UUID()
        try await sql.raw("""
            INSERT INTO study_data_grants (id, node_id, source_id, participant_id, study_id, enrollment_id,
                consent_id, publication_id, revision, accepted_at, event_id, received_at)
            VALUES (\(bind: id), \(bind: nodeID), \(bind: source.id), \(bind: source.participantID),
                \(bind: authority.studyID), \(bind: authority.enrollmentID), \(bind: authority.consentID),
                \(bind: authority.publicationID), \(bind: authority.revision), \(bind: acceptedAt),
                (SELECT event_id FROM clinical_event_nodes WHERE id = \(bind: nodeID)),
                (SELECT event.received_at FROM clinical_event_nodes n JOIN clinical_events event ON event.id = n.event_id
                    WHERE n.id = \(bind: nodeID)))
            """)
            .run()
        try await AuditRepository.recordMutation(.init(
            context: auditContext,
            action: .studyDataGranted,
            scope: .study(studyID: authority.studyID, groupID: authority.groupID),
            target: .init(id: id, version: String(authority.revision))
        ), on: database)
        return id
    }
}


extension ClinicalGrantStore {
    /// The outputs with the profile and measurement time that decide their collection.
    private static func collected(_ outputs: [Output]) throws -> [Output] {
        try FHIRHealthKitECGBoundary.collectionOutputs(FHIRWorkoutProjection.collectionOutputs(outputs))
    }

    private func authority(
        target: ClinicalEventTarget, interval: ConsentCollectionTimeline.Window, enrollment: Enrollment, outputs: [Output]
    ) async throws -> Authority {
        guard enrollment.$participant.id == source.participantID else { throw ServerError.notFound("Consent target not found") }
        guard enrollment.withdrawnAt == nil else { throw ServerError.forbidden("Enrollment is withdrawn") }
        let consent = interval.acceptance
        guard let publication = try await PublishedStudy.find(consent.publicationID, on: database),
              publication.$study.id == enrollment.$study.id, publication.revision == consent.revision,
              let study = try await Study.find(enrollment.$study.id, on: database) else {
            throw ServerError.forbidden("Exact reviewed publication is required for study data")
        }
        let selection = try Self.collected(outputs)
        let permitted = Set(selection.filter { output in
            guard let profile = output.collectionProfile else {
                return false
            }
            return !output.lacksRowEvidence
                && (try? output.measurementBounds.endsWithinTolerance(of: acceptedAt)) == true
                && publication.collectionPolicy.permits(
                    studyID: enrollment.$study.id,
                    revision: consent.revision,
                    profile: profile,
                    sourceKind: source.kind,
                    effectiveAt: output.effectiveAt,
                    consentAcceptedAt: consent.acceptedAt,
                    effectiveEnd: output.effectiveEnd,
                    preciseBounds: output.measurementBounds,
                    scope: consent.collectionScope,
                    adoptionEnd: interval.end,
                    requiresWorkoutRoute: output.isWorkoutRoute,
                    providerRegistrationID: providerRegistrationID,
                    sourceTypeIdentifier: output.sourceTypeIdentifier,
                    timeBasis: output.timeBasis,
                    rowExtent: output.rowExtent
                )
        }
        .map(\.fullURL))
        let selected = Set(target.outputFullURLs)
        try Self.requireCompleteSelection(selected, outputs: outputs)
        guard selected.isSubset(of: permitted) else {
            throw ServerError.forbidden("Requested output is absent or outside the exact consent's collection interval")
        }
        return .init(
            studyID: enrollment.$study.id,
            groupID: study.$group.id,
            enrollmentID: try enrollment.requireID(),
            consentID: target.consentID,
            publicationID: try publication.requireID(),
            revision: consent.revision,
            outputs: selected,
            custody: permitted
        )
    }
}


extension ClinicalGrantStore {
    /// A workout, an ECG and a clinical record with its attachments are each selected whole or not at all.
    static func requireCompleteSelection(_ selected: Set<String>, outputs: [Output]) throws {
        try FHIRWorkoutProjection.requireCompleteSelection(selected, outputs: outputs)
        try FHIRHealthKitECGBoundary.requireCompleteSelection(selected, outputs: outputs)
        try FHIRRecordingProjection.requireCompleteSelection(selected, outputs: outputs)
    }
}
