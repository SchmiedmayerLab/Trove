// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import TroveAPIServer
import TroveAPITypes


struct FrozenExportFile: Sendable {
    private struct ArchiveCapture: Encodable {
        let id: String
        let studyId: String
        let capturedAt: Date
        let versions: Components.Schemas.StudyDataVersions
        let scope: Components.Schemas.FrozenExportScope?
        let outputCount: Int
        let omissions: OmissionSummary
    }

    private struct ProjectedPayload {
        let digest: String
        let byteCount: Int
        let descriptors: StudyExportFHIRIndex.Member?
    }

    private struct ArchiveCodebook: Encodable {
        let fields: [String]
        let exclusions: [String]
        let omissions: OmissionSummary
    }

    private struct OmissionSummary: Encodable {
        let distinctOmittedRecordCount: Int64
        let path = StudyExportArchiveWriter.omissionCountsPath
    }

    private struct OmissionCountRow: Encodable {
        let profile: String
        let sourceTypeIdentifier: String
        let kind: CollectionOmissionEntry.Kind
        let code: String
        let count: Int64
    }

    private final class PayloadSpool: Sendable {
        let file: FileHandle

        init() throws {
            file = try StudyExportArchiveContents.openSpool()
        }

        deinit {
            try? file.close()
        }
    }

    private var manifest: Components.Schemas.FrozenExport
    private var recordCount = 0
    private let recordIndex: StudyExportRecordIndex
    // Internal so replay tests can append descriptors and index entries that disagree with the payloads.
    let entryIndex: StudyExportFHIRIndex
    private let payloads: PayloadSpool
    /// Each record output's encoded publication revisions, in record and output order.
    private let revisions: PayloadSpool
    private var omissionCounts: PayloadSpool?
    private var taskEnrollments: PayloadSpool?
    private var distinctOmittedRecordCount: Int64 = 0

    init(snapshot: ExportMembership.Header, outputCount: Int) throws {
        manifest = snapshot.manifest(outputCount: outputCount)
        recordIndex = try StudyExportRecordIndex()
        entryIndex = try StudyExportFHIRIndex()
        payloads = try PayloadSpool()
        revisions = try PayloadSpool()
    }

    private static func source(_ data: Data) -> StudyExportArchiveWriter.Source {
        var index = data.startIndex
        return { maximum in
            let end = index + min(maximum, data.endIndex - index)
            defer { index = end }
            return data.subdata(in: index..<end)
        }
    }

    private static func source(_ file: FileHandle, byteCount: Int) -> StudyExportArchiveWriter.Source {
        var remaining = byteCount
        return { maximum in
            guard remaining > 0 else {
                return Data()
            }
            let bytes = try file.read(upToCount: min(maximum, remaining)) ?? Data()
            remaining -= bytes.count
            return bytes
        }
    }

    /// The recorded lengths must fill the member's payload exactly before any of it is read.
    static func requireDefinitionLengths(_ lengths: [Int], fill payloadBytes: UInt64) throws {
        var remaining = payloadBytes
        for byteCount in lengths {
            guard byteCount > 0, UInt64(byteCount) <= remaining else { throw ServerError.unexpectedError }
            remaining -= UInt64(byteCount)
        }
        guard remaining == 0 else { throw ServerError.unexpectedError }
    }

    /// Matches the JSON encoder's sorted-key form of a membership row without holding its revisions as numbers.
    private func writeClinicalMembership(
        for entry: StudyExportRecordIndex.Entry,
        references: StudyExportFHIRIndex.References,
        encoder: JSONEncoder,
        to file: FileHandle
    ) async throws {
        let member = entry.member
        guard member.kind == .record else {
            return
        }
        guard member.outputs.count == member.versions.count, member.outputs.count == entry.revisionBytes.count else {
            throw ServerError.unexpectedError
        }
        for (index, output) in member.outputs.enumerated() {
            try Task.checkCancellation()
            guard let target = try await references.target(for: output.fullUrl) else { throw ServerError.unexpectedError }
            let byteCount = entry.revisionBytes[index]
            guard byteCount > 0, let publicationRevisions = try revisions.file.read(upToCount: byteCount),
                  publicationRevisions.count == byteCount else { throw ServerError.unexpectedError }
            var row = Data(#"{"isCurrent":"#.utf8)
            row.append(try encoder.encode(output.isCurrent))
            row.append(Data(#","publicationRevisions":"#.utf8))
            row.append(publicationRevisions)
            row.append(Data(#","resource":"#.utf8))
            row.append(try encoder.encode(target))
            row.append(Data(#","sourceProfiles":"#.utf8))
            row.append(try encoder.encode(output.sourceProfiles))
            row.append(Data(#","version":"#.utf8))
            row.append(try encoder.encode(member.versions[index]))
            row.append(Data("}\n".utf8))
            try file.write(contentsOf: row)
        }
    }

    private func spool(
        _ projection: StudyExportProjection, definitions: Bool = false
    ) throws -> ProjectedPayload {
        var hash = SHA256()
        var byteCount = 0
        var descriptorCount: UInt64 = 0
        let payload = payloads.file
        let entries = entryIndex
        try projection.write { bytes in
            hash.update(data: bytes)
            byteCount += bytes.count
            if definitions { try payload.write(contentsOf: bytes) }
        } visit: { value, bytes in
            if !definitions {
                try entries.append(.init(value, byteCount: bytes.count))
                try payload.write(contentsOf: bytes)
                descriptorCount += 1
            }
        } chunk: { bytes in
            guard !definitions else { throw ServerError.unexpectedError }
            try payload.write(contentsOf: bytes)
        } visitStreamed: { streamed, count in
            try entries.append(.init(address: streamed.address, type: streamed.type, id: streamed.id, byteCount: count))
            descriptorCount += 1
        }
        return ProjectedPayload(
            digest: hash.finalize().map { String(format: "%02x", $0) }.joined(),
            byteCount: byteCount,
            descriptors: definitions ? nil : try .init(count: descriptorCount, end: entryIndex.offset())
        )
    }

    // Internal so replay tests can append index entries that disagree with the spools.
    mutating func appendIndex(_ entry: StudyExportRecordIndex.Entry, payloadEnd: (UInt64) -> UInt64 = { $0 }) throws {
        var entry = entry
        entry.payloadEnd = try payloadEnd(payloads.file.offset())
        try recordIndex.append(entry)
        recordCount += 1
    }

    mutating func renderOmissions(jobID: UUID, on sql: any SQLDatabase) async throws {
        let spool = try PayloadSpool()
        distinctOmittedRecordCount = try await StudyExportOmissionCounts.render(jobID: jobID, on: sql) { reason, count in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let row = OmissionCountRow(
                profile: reason.profile, sourceTypeIdentifier: reason.sourceTypeIdentifier, kind: reason.kind, code: reason.code, count: count
            )
            try spool.file.write(contentsOf: encoder.encode(row))
            try spool.file.write(contentsOf: Data([0x0A]))
        }
        omissionCounts = spool
    }

    /// `revisions` returns one output node's publication revisions in ascending order.
    mutating func append(
        clinical record: StudyDataExportStore.ProjectedRecord,
        outputs: [StudyDataQuery.Output],
        header: ExportMembership.Header,
        revisions: (UUID) throws -> [Int]
    ) throws {
        guard let first = outputs.first, outputs.count == record.outputs.count else { throw ServerError.unexpectedError }
        let payload = try spool(record.projection)
        let versions = outputs.map { node in
            FHIRValidationClient.digest(Data("\(header.studyID.uuidString)/\(node.nodeID.uuidString)".utf8))
        }
        var revisionBytes: [Int] = []
        var publicationRevisions: Set<Int> = []
        for output in outputs {
            let granted = try revisions(output.nodeID)
            let bytes = try JSONEncoder().encode(granted)
            try self.revisions.file.write(contentsOf: bytes)
            revisionBytes.append(bytes.count)
            publicationRevisions.formUnion(granted)
        }
        let member = Components.Schemas.FrozenExportMember(
            line: recordCount + 1,
            kind: .record,
            bundleId: record.id.uuidString,
            subjectSystem: "urn:trove:study:" + header.studyID.uuidString.lowercased() + ":participants",
            subjectId: first.enrollmentID.uuidString.lowercased(),
            versions: versions,
            outputs: record.outputs,
            sha256: payload.digest,
            byteCount: payload.byteCount,
            publicationRevisions: publicationRevisions.sorted()
        )
        try appendIndex(.init(member: member, revisionBytes: revisionBytes, descriptors: payload.descriptors))
    }

    mutating func append(
        definitions projection: StudyExportProjection, publication: UUID, revision: Int, originalQuestionnaires: [UUID: Data]
    ) throws {
        let payload = try spool(projection, definitions: true)
        let ordered = originalQuestionnaires.sorted { $0.key.uuidString < $1.key.uuidString }
        let originals: [StudyExportRecordIndex.Original] = try ordered.map { component, bytes in
            try payloads.file.write(contentsOf: bytes)
            return .init(component: component, byteCount: bytes.count)
        }
        let member = Components.Schemas.FrozenExportMember(
            line: recordCount + 1,
            kind: .definitions,
            bundleId: publication.uuidString.lowercased(),
            versions: [],
            outputs: [],
            sha256: payload.digest,
            byteCount: payload.byteCount,
            publicationRevisions: [revision]
        )
        try appendIndex(.init(member: member, originals: originals))
    }

    mutating func append(task: TaskExportMember, projection: StudyExportProjection) throws {
        let payload = try spool(projection)
        let subject = TaskExportMember.subject(study: task.instrument.studyID, enrollment: task.enrollment)
        let member = Components.Schemas.FrozenExportMember(
            line: recordCount + 1,
            kind: .task,
            bundleId: task.occurrence,
            subjectSystem: subject.system,
            subjectId: subject.value,
            taskStatus: Components.Schemas.FrozenExportMember.TaskStatusPayload(rawValue: task.status.rawValue),
            taskStatusReason: task.excused ? .excused : nil,
            versions: task.completion.map { ["QuestionnaireResponse/" + $0.id.uuidString.lowercased() + "/_history/" + String($0.version)] } ?? [],
            outputs: [],
            sha256: payload.digest,
            byteCount: payload.byteCount,
            publicationRevisions: [task.instrument.revision]
        )
        try appendIndex(.init(member: member, descriptors: payload.descriptors))
    }
}


extension FrozenExportFile {
    /// Bounds a member's rewritten resource lines. The server addresses an entry as `urn:uuid:` and its UUID id
    /// (task addresses are longer), and the target is the resource type, an escaped slash and the same id, so a
    /// `reference` member grows by less than half. Twice the payload stops short addresses from expanding without limit.
    static func resourceBudget(payloadBytes: UInt64) -> UInt64 {
        let (budget, overflow) = payloadBytes.multipliedReportingOverflow(by: 2)
        return overflow ? .max : budget
    }

    /// The task renderer supplies a replay populated exclusively by its frozen task pages.
    nonisolated(nonsending) mutating func renderTaskEnrollments(
        from replay: StudyExportCaptureStore.Replay, header: ExportMembership.Header
    ) async throws {
        let spool = try PayloadSpool()
        let file = spool.file
        try file.write(contentsOf: Data(#"{"entry":["#.utf8))
        var hasEntry = false
        try await replay.forEachEnrollment { id, end in
            if hasEntry { try file.write(contentsOf: Data([0x2C])) }
            let entry = try StudyTaskProjection.enrollmentEntry(study: header.studyID, enrollment: id, endsAt: end, capturedAt: header.capturedAt)
            try file.write(contentsOf: entry.encoded(maximumBytes: StudyExportLimits.standard.bundleBytes))
            hasEntry = true
        }
        guard hasEntry else { throw ServerError.unexpectedError }
        try file.write(contentsOf: Data(#"],"resourceType":"Bundle","type":"collection"}"#.utf8))
        taskEnrollments = spool
        manifest.codebook.append(
            "Use task-enrollments.json with the publication definitions to resolve Task enrollment references. " +
                "It contains one ResearchSubject per enrollment represented by an exported Task. " +
                "Clinical ResearchSubject snapshots describe their individual events."
        )
    }

    nonisolated(nonsending) mutating func writeArchive(to sink: StudyExportArchiveSink) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { time, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(TroveDateTranscoder().encode(time))
        }
        let omissions = OmissionSummary(distinctOmittedRecordCount: distinctOmittedRecordCount)
        let capture = try encoder.encode(ArchiveCapture(
            id: manifest.id,
            studyId: manifest.studyId,
            capturedAt: manifest.capturedAt,
            versions: manifest.versions,
            scope: manifest.scope,
            outputCount: manifest.outputCount,
            omissions: omissions
        ))
        var archive = try await StudyExportArchiveContents(capture: Self.source(capture)) { chunk in
            try await sink.write(chunk)
        }
        try await writeMembers(to: &archive, encoder: encoder)
        try await writeTaskEnrollments(to: &archive)
        if let counts = omissionCounts?.file {
            let byteCount = try counts.offset()
            try counts.seek(toOffset: 0)
            try await archive.append(.omissionCounts, byteCount: byteCount) { maximum in
                try counts.read(upToCount: maximum) ?? Data()
            }
        } else {
            try await archive.append(.omissionCounts, byteCount: 0, read: Self.source(Data()))
        }
        var fields = manifest.codebook
        fields.append(
            "The omission file groups retained omissions by profile, source type, kind and reason. " +
                "Each group counts an omission once. The total counts each retained omission once across all reasons and eligible targets."
        )
        let codebook = try encoder.encode(ArchiveCodebook(fields: fields, exclusions: manifest.exclusions, omissions: omissions))
        let receipt = try await archive.finish(codebookByteCount: UInt64(codebook.count), readCodebook: Self.source(codebook))
        guard let byteCount = Int(exactly: receipt.byteCount) else { throw StudyExportArchiveWriter.Failure.archiveSizeOverflow }
        manifest.status = .ready
        manifest.preparation = nil
        manifest.recordCount = recordCount
        manifest.byteCount = byteCount
        manifest.sha256 = receipt.sha256
    }

    nonisolated(nonsending) private func writeTaskEnrollments(to archive: inout StudyExportArchiveContents) async throws {
        guard let enrollments = taskEnrollments?.file else {
            return
        }
        let byteCount = try enrollments.seekToEnd()
        try enrollments.seek(toOffset: 0)
        try await archive.append(.definition(filename: "task-enrollments.json"), byteCount: byteCount) { limit in
            try enrollments.read(upToCount: limit) ?? Data()
        }
    }

    nonisolated(nonsending) private func writeMembers(
        to archive: inout StudyExportArchiveContents, encoder: JSONEncoder
    ) async throws {
        var partitions = StudyExportFHIRPartitions()
        let clinicalMembership = try StudyExportArchiveContents.openSpool()
        defer { try? clinicalMembership.close() }
        let file = payloads.file
        let endOfPayloads = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let endOfEntries = try entryIndex.rewind()
        let endOfRevisions = try revisions.file.seekToEnd()
        try revisions.file.seek(toOffset: 0)
        _ = try recordIndex.records.rewind()
        for ordinal in 0..<recordCount {
            try Task.checkCancellation()
            guard let entry = try recordIndex.records.next(), entry.member.line == ordinal + 1 else { throw ServerError.unexpectedError }
            let start = try file.offset()
            guard start <= entry.payloadEnd, entry.payloadEnd <= endOfPayloads else { throw ServerError.unexpectedError }
            if entry.member.kind == .definitions {
                try await writeDefinitions(entry, payloadBytes: entry.payloadEnd - start, to: &archive)
            } else {
                // The descriptor reads enforce the end as well. Checking it here rejects the span before its database opens.
                guard let span = entry.descriptors, span.end <= endOfEntries else { throw ServerError.unexpectedError }
                let payloadBytes = entry.payloadEnd - start
                var budget = Self.resourceBudget(payloadBytes: payloadBytes)
                try await StudyExportFHIRIndex.References.with(entryIndex, member: span, payloadBytes: payloadBytes) { references in
                    try await writeClinicalMembership(for: entry, references: references, encoder: encoder, to: clinicalMembership)
                    for _ in 0..<span.count {
                        try Task.checkCancellation()
                        guard let descriptor = try entryIndex.next(through: span.end) else { throw ServerError.unexpectedError }
                        try descriptor.requirePayload(in: file, through: entry.payloadEnd)
                        try await writeResource(descriptor, references: references, budget: &budget, to: &partitions, archive: &archive)
                    }
                    guard try entryIndex.offset() == span.end else { throw ServerError.unexpectedError }
                }
            }
            guard try file.offset() == entry.payloadEnd else { throw ServerError.unexpectedError }
        }
        guard try entryIndex.offset() == endOfEntries, try recordIndex.records.next() == nil,
              try file.offset() == endOfPayloads, try revisions.file.offset() == endOfRevisions else { throw ServerError.unexpectedError }
        try await partitions.finish(to: &archive)
        let membershipBytes = try clinicalMembership.offset()
        try clinicalMembership.seek(toOffset: 0)
        try await archive.append(.clinicalMembership, byteCount: membershipBytes) { limit in
            try clinicalMembership.read(upToCount: limit) ?? Data()
        }
    }

    /// Rewrites each resource once from the payload file's offset, which the caller has checked against the member's end.
    /// A line up to one chunk stays in memory; a longer line is staged in a spool so its exact length is known before
    /// the partition decides whether to roll. Each chunk counts against the member's `budget`.
    nonisolated(nonsending) private func writeResource(
        _ descriptor: StudyExportFHIRResources.Entry,
        references: StudyExportFHIRIndex.References,
        budget: inout UInt64,
        to partitions: inout StudyExportFHIRPartitions,
        archive: inout StudyExportArchiveContents
    ) async throws {
        let file = payloads.file
        var line = Data()
        var staged: FileHandle?
        defer { try? staged?.close() }
        let byteCount = try await StudyExportResourceWriter.write(descriptor, from: file, target: references.target(for:)) { chunk in
            guard UInt64(chunk.count) <= budget else { throw StudyProjectionJSON.Failure.outputTooLarge }
            budget -= UInt64(chunk.count)
            if let staged {
                try staged.write(contentsOf: chunk)
            } else if line.count + chunk.count <= StudyExportArchiveWriter.chunkSize {
                line.append(chunk)
            } else {
                let spool = try StudyExportArchiveContents.openSpool()
                staged = spool
                try spool.write(contentsOf: line)
                try spool.write(contentsOf: chunk)
                line = Data()
            }
        }
        try await partitions.append(byteCount: byteCount, type: descriptor.type, to: &archive) { sink in
            guard let staged else {
                return try sink(line)
            }
            try staged.seek(toOffset: 0)
            while let bytes = try staged.read(upToCount: StudyExportArchiveWriter.chunkSize), !bytes.isEmpty {
                try Task.checkCancellation()
                try sink(bytes)
            }
        }
    }

    nonisolated(nonsending) private func writeDefinitions(
        _ entry: StudyExportRecordIndex.Entry, payloadBytes: UInt64, to archive: inout StudyExportArchiveContents
    ) async throws {
        let member = entry.member
        guard entry.descriptors == nil, let revision = member.publicationRevisions.first else { throw ServerError.unexpectedError }
        let files = [("publication-\(revision).json", member.byteCount)] + entry.originals.map { original in
            ("questionnaire-\(revision)-\(original.component.uuidString.lowercased()).json", original.byteCount)
        }
        try Self.requireDefinitionLengths(files.map(\.1), fill: payloadBytes)
        for (filename, byteCount) in files {
            try Task.checkCancellation()
            try await archive.append(
                .definition(filename: filename), byteCount: UInt64(byteCount), read: Self.source(payloads.file, byteCount: byteCount)
            )
        }
    }

    /// Writes and checks the index. This can take long and leaves the execution to the heartbeat.
    func insertIndex(under lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws {
        try await recordIndex.insert(count: recordCount, under: lease, on: sql)
    }

    /// Ends the attempt with its ready file. This locks the execution, so only the commit may follow.
    func insert(content: StudyExportArchiveStorage.Descriptor, on database: any Database) async throws {
        guard database.inTransaction, let sql = database as? any SQLDatabase else { throw AuditError.transactionRequired }
        guard let count = manifest.byteCount, let byteCount = UInt64(exactly: count), manifest.recordCount == recordCount else {
            throw ServerError.unexpectedError
        }
        try content.requireContent(byteCount: byteCount, sha256: manifest.sha256)
        let summary = try JSONEncoder().encode(manifest)
        let descriptor = try JSONEncoder().encode(content)
        let lease = StudyExportExecution.Lease(jobID: content.scope.jobID, attemptID: content.scope.attemptID)
        let inserted = try await sql.raw("""
            INSERT INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
            VALUES (\(bind: lease.jobID), \(bind: lease.attemptID), \(bind: summary), \(bind: recordCount), \(bind: descriptor))
            RETURNING id
            """)
            .first()
        // A refused seal rolls back the index and disclosure along with the ready row.
        guard inserted != nil else { throw ServerError.conflict("Export execution lease expired or was replaced") }
    }
}
