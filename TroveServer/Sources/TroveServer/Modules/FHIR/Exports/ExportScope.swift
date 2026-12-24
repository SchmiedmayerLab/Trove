// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveSensorKitFHIR
import SQLKit
import TroveAPITypes


struct ExportScope: Sendable {
    typealias Value = Components.Schemas.FrozenExportScope
    typealias Measurement = Components.Schemas.FrozenExportMeasurementType

    private struct SelectorKey: Hashable {
        let profile: [UInt8]
        let token: [UInt8]

        init(_ selector: Measurement) {
            profile = Array(selector.profile.utf8)
            token = Array((selector.sourceTypeIdentifier ?? "").utf8)
        }

        func precedes(_ other: Self) -> Bool {
            profile == other.profile ? token.lexicographicallyPrecedes(other.token) : profile.lexicographicallyPrecedes(other.profile)
        }
    }

    static let full = Value(tasksAndQuestionnaires: true, allMeasurements: true, clinicalDocuments: true)

    /// Use the same closed catalog and time-basis rules that classify documents at validation. A clinical record's
    /// attachments are documents of the same record.
    private static let documents: [Measurement] = [CollectionObservationProfile.clinicalDocument, .cdaDocument].flatMap { profile in
        profile.nativeSources.flatMap { source -> [Measurement] in
            let token = source.sourceTypeIdentifier
            guard CollectionTimeBasis.required(profile: profile.rawValue, sourceTypeIdentifier: token) != .measurementTime else {
                return []
            }
            let attachment = FHIRRecordingProjection.clinicalAttachmentProfile
            let attached = CollectionTimeBasis.required(profile: attachment, sourceTypeIdentifier: token) == .clinicalRecordDownload
            return [Measurement(profile: profile.rawValue, sourceTypeIdentifier: token)]
                + (attached ? [Measurement(profile: attachment, sourceTypeIdentifier: token)] : [])
        }
    }

    static var invalidSubjects: ServerError {
        .badRequest("Export subject IDs must identify eligible enrollments in this study")
    }

    let value: Value
    private let subjects: [UUID]? // swiftlint:disable:this discouraged_optional_collection

    init(_ input: Value?) throws {
        var normalized = input ?? Self.full
        let selectors = normalized.measurementTypes ?? []
        guard selectors.count <= 256, (normalized.subjectIds?.count ?? 0) <= 1000,
              !normalized.allMeasurements || selectors.isEmpty else {
            throw ServerError.badRequest("Invalid export scope selection")
        }
        for selector in selectors {
            guard (1...512).contains(selector.profile.utf8.count),
                  let url = URL(string: selector.profile, encodingInvalidCharacters: false), url.scheme != nil,
                  !selector.profile.utf8.contains(0),
                  selector.sourceTypeIdentifier.map({ (1...256).contains($0.utf8.count) && !$0.utf8.contains(0) }) ?? true else {
                throw ServerError.badRequest("Invalid export measurement selector")
            }
        }
        let profiles = Set(selectors.filter { $0.sourceTypeIdentifier == nil }.map { SelectorKey($0).profile })
        var unique: [SelectorKey: Measurement] = [:]
        for selector in selectors {
            let key = SelectorKey(selector)
            if selector.sourceTypeIdentifier == nil || !profiles.contains(key.profile) {
                unique[key] = selector
            }
        }
        normalized.measurementTypes = unique.isEmpty ? nil : unique.sorted { $0.key.precedes($1.key) }.map(\.value)
        if let ids = normalized.subjectIds {
            let canonical = try Set(ids.map { try $0.requireId().uuidString.lowercased() }).sorted()
            normalized.subjectIds = canonical
            subjects = try canonical.map { try $0.requireId() }
        } else {
            subjects = nil
        }
        do {
            normalized.start = try normalized.start.map(TaskOccurrenceStore.microseconds)
            normalized.end = try normalized.end.map(TaskOccurrenceStore.microseconds)
            _ = try normalized.start.map(RecordedInstant.init(authorityDate:))
            _ = try normalized.end.map(RecordedInstant.init(authorityDate:))
        } catch {
            throw ServerError.badRequest("Invalid export time range")
        }
        if let start = normalized.start, let end = normalized.end, start >= end {
            throw ServerError.badRequest("Export time range must end after its start")
        }
        value = normalized
    }

    /// Compare the same bytes recorded by the audit, including the exact selector spellings.
    static func sameSelection(_ lhs: Value, _ rhs: Value) throws -> Bool {
        try canonicalBytes(lhs) == canonicalBytes(rhs)
    }

    static func auditVersion(_ scope: Value) throws -> String {
        "scope-sha256:" + FHIRValidationClient.digest(try canonicalBytes(scope))
    }

    private static func canonicalBytes(_ scope: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TroveDateTranscoder().encode(date))
        }
        return try encoder.encode(scope)
    }

    private static func collation(on sql: any SQLDatabase) -> String {
        sql.dialect.name == "sqlite" ? "BINARY" : "C"
    }

    private static func matches(_ selectors: [Measurement], collation: String) -> SQLQueryString {
        selectors.reduce(into: SQLQueryString("FALSE")) { predicate, selector in
            let profile: SQLQueryString = "f.profile COLLATE \(ident: collation) = \(bind: selector.profile)"
            if let token = selector.sourceTypeIdentifier {
                // An output without a source token, such as a task observation, matches no qualified selector.
                let source: SQLQueryString = "f.source_type_identifier COLLATE \(ident: collation) = \(bind: token)"
                predicate = "\(predicate) OR (\(profile) AND COALESCE(\(source), FALSE))"
            } else {
                predicate = "\(predicate) OR \(profile)"
            }
        }
    }

    private static func isSampled(_ facts: ValidatedExchangeEvent.Output) -> Bool {
        if facts.value == .sampledData || facts.profile == CollectionObservationProfile.electrocardiogram.rawValue {
            return true
        }
        guard facts.value == .components, let source = facts.sourceTypeIdentifier,
              let profile = CollectionObservationProfile(rawValue: facts.profile) else {
            return false
        }
        return profile.sensorKitSources.contains {
            $0.sourceToken == source && $0.observation?.valueShape == .sampledDataComponent
        }
    }

    func subjectPredicate(column: SQLQueryString) -> SQLQueryString {
        guard let subjects else {
            return "TRUE"
        }
        return subjects.isEmpty ? "FALSE" : "\(column) IN (\(binds: subjects))"
    }

    func validateCaptureSubjects(studyID: UUID, on sql: any SQLDatabase) async throws {
        guard let subjects, !subjects.isEmpty else {
            return
        }
        let row = try await sql.raw("""
            SELECT COUNT(*) AS count FROM enrollments e
            WHERE e.study_id = \(bind: studyID) AND e.withdrawn_at IS NULL AND \(subjectPredicate(column: "e.id"))
            """)
            .first()
        guard try row?.decode(column: "count", as: Int.self) == subjects.count else { throw Self.invalidSubjects }
    }

    /// Resolve only eligible subjects in this study. The fence rechecks these owners after locking.
    func subjectOwners(studyID: UUID, on sql: any SQLDatabase) async throws -> [UUID: UUID] {
        guard let subjects, !subjects.isEmpty else {
            return [:]
        }
        let rows = try await sql.raw("""
            SELECT e.id, e.participant_id FROM enrollments e
            WHERE e.study_id = \(bind: studyID) AND e.withdrawn_at IS NULL AND \(subjectPredicate(column: "e.id"))
            """)
            .all()
        guard rows.count == subjects.count else { throw Self.invalidSubjects }
        return try Dictionary(uniqueKeysWithValues: rows.map {
            (try $0.decode(column: "id", as: UUID.self), try $0.decode(column: "participant_id", as: UUID.self))
        })
    }

    // swiftlint:disable:next discouraged_optional_collection
    func sealSubjectOwners(studyID: UUID, on sql: any SQLDatabase) async throws -> [ExportMembership.Header.SubjectOwner]? {
        guard subjects != nil else {
            return nil
        }
        return try await subjectOwners(studyID: studyID, on: sql)
            .map { ExportMembership.Header.SubjectOwner(enrollmentID: $0.key, participantID: $0.value) }
            .sorted { $0.enrollmentID.uuidString < $1.enrollmentID.uuidString }
    }

    // swiftlint:disable:next discouraged_optional_collection
    func verifiedSubjectOwners(_ sealed: [ExportMembership.Header.SubjectOwner]?) throws -> [UUID: UUID]? {
        guard let subjects else {
            guard sealed == nil else { throw ServerError.forbidden }
            return nil
        }
        guard let sealed, sealed.map(\.enrollmentID) == subjects else { throw ServerError.forbidden }
        return Dictionary(uniqueKeysWithValues: sealed.map { ($0.enrollmentID, $0.participantID) })
    }

    func outputPredicate(on sql: any SQLDatabase) throws -> SQLQueryString {
        let subjects = subjectPredicate(column: "e.id")
        let categories = categoryPredicate(collation: Self.collation(on: sql))
        let time = try timePredicate(on: sql)
        return "\(subjects) AND (\(categories)) AND \(time)"
    }

    /// An omitted point is selected on [start, end); a nonempty omitted period must overlap that window.
    func omissionPredicate(on sql: any SQLDatabase) -> SQLQueryString {
        let subjects = subjectPredicate(column: "e.id")
        let categories = categoryPredicate(collation: Self.collation(on: sql))
        var time: SQLQueryString = "TRUE"
        if let start = value.start {
            time = """
                CASE WHEN f.effective_end > f.effective_start THEN f.effective_end > \(bind: start)
                     ELSE f.effective_start >= \(bind: start) END
                """
        }
        if let end = value.end {
            time = "(\(time)) AND f.effective_start < \(bind: end)"
        }
        return "\(subjects) AND (\(categories)) AND (\(time))"
    }

    private func categoryPredicate(collation: String) -> SQLQueryString {
        let hasMeasurements = value.allMeasurements || value.measurementTypes != nil
        if value.clinicalDocuments && value.allMeasurements {
            return "TRUE"
        }
        if !value.clinicalDocuments && !hasMeasurements {
            return "FALSE"
        }
        let documents = Self.matches(Self.documents, collation: collation)
        guard hasMeasurements else {
            return documents
        }
        let measurements: SQLQueryString = value.allMeasurements ? "TRUE" : Self.matches(value.measurementTypes ?? [], collation: collation)
        if value.clinicalDocuments {
            return "(\(documents)) OR (\(measurements))"
        }
        return "NOT (\(documents)) AND (\(measurements))"
    }

    /// Batch rows use exact point and interval selection. Other measurement recordings and sampled
    /// data need a retained extent wholly inside the window before disclosing an indivisible payload.
    func includesRecording(_ facts: ValidatedExchangeEvent.Output, rowExtent: RecordingRowExtent?) throws -> Bool {
        guard value.start != nil || value.end != nil else {
            return true
        }
        if let rowExtent {
            return try rowExtent.isSelected(windowStart: value.start, windowEnd: value.end)
        }
        let isMeasurementRecording = facts.value == .recording && CollectionTimeBasis.required(
            profile: facts.profile, sourceTypeIdentifier: facts.sourceTypeIdentifier
        ) == .measurementTime
        guard isMeasurementRecording || Self.isSampled(facts) else {
            return true
        }
        let bounds = facts.measurementBounds
        guard let end = bounds.end else {
            return false
        }
        let lower = try value.start.map(RecordedInstant.init(authorityDate:))
        let upper = try value.end.map(RecordedInstant.init(authorityDate:))
        return (lower.map { bounds.start >= $0 } ?? true) && (upper.map { end < $0 } ?? true)
    }

    private func timePredicate(on sql: any SQLDatabase) throws -> SQLQueryString {
        let collation = Self.collation(on: sql)
        let start: SQLQueryString = "(f.effective_seconds, f.effective_fraction COLLATE \(ident: collation))"
        let end: SQLQueryString = "(f.effective_end_seconds, f.effective_end_fraction COLLATE \(ident: collation))"
        var predicate: SQLQueryString = "TRUE"
        if let date = value.start {
            let lower = try RecordedInstant(authorityDate: date)
            let boundary: SQLQueryString = "(\(bind: lower.seconds), \(bind: lower.fraction))"
            let batchFormats = RecordingRowExtent.batchFormats.map(\.rawValue)
            let batch: SQLQueryString = """
                f.value_kind = 'recording' AND f.code_system = \(bind: FHIRRecordingProjection.formatSystem) AND f.code IN (\(binds: batchFormats))
                """
            // The envelope can end on a point row at the inclusive lower bound.
            // Send that batch to the retained row check, keeping period overlap strict elsewhere.
            predicate = """
                (CASE WHEN \(end) > \(start) THEN (\(end) > \(boundary) OR (\(end) = \(boundary) AND \(batch)))
                      ELSE \(start) >= \(boundary) END)
                """
        }
        if let date = value.end {
            let upper = try RecordedInstant(authorityDate: date)
            predicate = "\(predicate) AND \(start) < (\(bind: upper.seconds), \(bind: upper.fraction))"
        }
        return predicate
    }
}
