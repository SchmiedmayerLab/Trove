// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract


/// Collects one captured event's verified grant pages for the archive renderer. Each node keeps one bit per
/// publication revision and its earliest grant. Grant IDs beyond the first page go to the Provenance spool.
struct StudyExportClinicalRecord {
    /// Revisions are positive, so bit `revision - 1` records one.
    struct Revisions: Sendable {
        /// Bounds each node's set to 8 KiB. Publication stops at the same revision; a larger one fails the export.
        static let maximumRevision = PublishedStudy.maximumRevision

        private var words: [UInt64] = []

        var isEmpty: Bool { words.allSatisfy { $0 == 0 } }

        /// Ascending revisions.
        var sorted: [Int] {
            var result: [Int] = []
            for (index, word) in words.enumerated() where word != 0 {
                for bit in 0..<64 where word & (1 << UInt64(bit)) != 0 {
                    result.append(index * 64 + bit + 1)
                }
            }
            return result
        }

        mutating func insert(_ revision: Int) throws {
            guard revision > 0 else { throw ServerError.unexpectedError }
            guard revision <= Self.maximumRevision else {
                throw ServerError.internalServerError(
                    "Publication revision \(revision) exceeds the export limit of \(Self.maximumRevision)",
                    title: "Export Revision Limit Exceeded"
                )
            }
            let (word, bit) = (revision - 1).quotientAndRemainder(dividingBy: 64)
            if word >= words.count { words.append(contentsOf: repeatElement(0, count: word - words.count + 1)) }
            words[word] |= 1 << UInt64(bit)
        }

        mutating func formUnion(_ other: Self) {
            if other.words.count > words.count { words.append(contentsOf: repeatElement(0, count: other.words.count - words.count)) }
            for (index, word) in other.words.enumerated() { words[index] |= word }
        }
    }

    private struct Earliest {
        let revision: Int
        let id: UUID
    }

    let eventID: UUID
    private let event: StudyExportCaptureStore.Event
    private let enrollments: [UUID: UUID]
    private let header: ExportMembership.Header
    private let context: StudyPointExport.Context
    private var revisions: [UUID: Revisions] = [:]
    private var earliest: [UUID: Earliest] = [:]
    /// The first page stays in memory. Only a larger event opens the spool.
    private var grants: [UUID] = []
    private var provenance: StudyExportProvenance?

    init(_ event: StudyExportCaptureStore.Event, header: ExportMembership.Header) throws {
        guard let first = event.outputs.first else { throw ServerError.unexpectedError }
        var context = try StudyDataIdentifiers(studyID: header.studyID).context(
            enrollmentID: first.enrollmentID, endsAt: event.enrollmentEnd, recordedAt: header.capturedAt
        )
        context.projectionIdentity = StudyProjectionIdentity(captureSeed: header.projectionSeed, event: first.eventID)
        context.filtersClinicalOutputs = true
        eventID = first.eventID
        enrollments = Dictionary(event.outputs.map { ($0.nodeID, $0.enrollmentID) }) { first, _ in first }
        guard enrollments.count == event.outputs.count else { throw ServerError.unexpectedError }
        self.event = event
        self.header = header
        self.context = context
    }

    /// Batches arrive in strictly ascending grant ID order across the whole event.
    mutating func append(_ batch: [StudyDataFence.Grant]) throws {
        for grant in batch {
            guard enrollments[grant.nodeID] == grant.enrollmentID else { throw ServerError.unexpectedError }
            if let provenance {
                try provenance.appendGrant(grant.id)
            } else {
                guard grants.last.map({ $0 < grant.id }) ?? true else { throw ServerError.unexpectedError }
                grants.append(grant.id)
                if grants.count > StudyExportCaptureStore.grantsPerPage {
                    let spool = try StudyExportProvenance(context: context)
                    for id in grants { try spool.appendGrant(id) }
                    grants = []
                    provenance = spool
                }
            }
            try revisions[grant.nodeID, default: Revisions()].insert(grant.revision)
            // A recording links through its node's first grant in revision, then grant ID order.
            if earliest[grant.nodeID].map({ (grant.revision, grant.id) < ($0.revision, $0.id) }) ?? true {
                earliest[grant.nodeID] = Earliest(revision: grant.revision, id: grant.id)
            }
        }
    }

    /// The grant that links a node's recording.
    func recordingGrant(node: UUID) -> UUID? {
        earliest[node]?.id
    }

    /// The node's publication revisions in ascending order.
    func revisions(node: UUID) -> [Int] {
        revisions[node]?.sorted ?? []
    }

    /// The caller verified `retained` and every grant page of this event in the current transaction.
    func project(_ retained: ValidatedExchangeEvent, versions: StudyDataQuery.Versions) throws -> StudyDataExportStore.ProjectedRecord {
        let identities = StudyDataIdentifiers(studyID: header.studyID)
        var nodes: [String: UUID] = [:]
        var all = Revisions()
        for output in event.outputs {
            guard let granted = revisions[output.nodeID], !granted.isEmpty,
                  nodes.updateValue(output.nodeID, forKey: output.fullURL) == nil else { throw ServerError.unexpectedError }
            all.formUnion(granted)
        }
        guard revisions.count == event.outputs.count, let enrollmentID = event.outputs.first?.enrollmentID else {
            throw ServerError.unexpectedError
        }
        var studies: [Int: StudyEnrollment] = [:]
        for revision in all.sorted {
            studies[revision] = try identities.enrollment(id: enrollmentID, revision: revision)
        }
        let byURL = nodes.compactMapValues { revisions[$0] }
        let associations = StudyPointExport.Associations(outputs: Set(nodes.keys), enrollments: Set(studies.values)) { [studies] url in
            byURL[url]?.sorted.compactMap { studies[$0] } ?? []
        }
        let recordingURLs = StudyDataExportStore.recordingURLs(retained, studyID: header.studyID, versions: versions) { address in
            nodes[address].flatMap(recordingGrant(node:))
        }
        let taskSource = try retained.frozenTaskLineage.map { try Self.taskSource(responseReference: $0.responseReference) }
        let result = try StudyPointExport.build(
            retained,
            associations: associations,
            context: context,
            receivesDeviceUnitIdentifiers: event.receivesDeviceUnits,
            derivation: { try derivation(addresses: $0, policies: $1, taskSource: taskSource) },
            recordingURLs: recordingURLs
        )
        return try StudyDataExportStore.record(result, outputs: event.outputs)
    }

    private func derivation(addresses: [String], policies: [String], taskSource: StudyProjectionJSON?) throws -> StudyPointExport.Derivation {
        guard let provenance else {
            return .entry(try StudyPointExport.derivation(
                addresses: addresses, grantIDs: grants, context: context, policies: policies, taskSource: taskSource
            ))
        }
        for address in addresses { try provenance.appendTarget(address) }
        return .streamed(try provenance.finish(policies: policies, taskSource: taskSource).streamed)
    }
}


extension StudyExportClinicalRecord {
    static func taskSource(responseReference: String?) throws -> StudyProjectionJSON {
        var what = try ["type": StudyProjectionJSON.string("QuestionnaireResponse")]
        if let responseReference {
            what["reference"] = try .string(responseReference)
        } else {
            what["display"] = try .string("Questionnaire response")
        }
        return try .object(["role": .string("source"), "what": .object(what)])
    }
}
