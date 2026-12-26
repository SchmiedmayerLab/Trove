// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


struct FrozenExportFileTests {
    // Each identity is fixed for the test process, so two renders of the same members can be compared.
    static let study = UUID()
    private static let capture = UUID()
    private static let seed = UUID()
    private static let publication = UUID()
    private static let node = UUID()
    static let enrollment = UUID()
    private static let component = UUID()
    private static let questionnaire = Data(#"{"resourceType":"Questionnaire"}"#.utf8)

    static func projection(_ entries: [String]) throws -> StudyExportProjection {
        let values = try entries.map { try StudyProjectionJSON.readResult(Data($0.utf8)) }
        return try StudyExportProjection(
            fields: ["resourceType": .string("Bundle"), "type": .string("collection")], count: values.count
        ) { values[$0] }
    }

    static func decode<Value: Decodable>(_ json: String) throws -> Value {
        try JSONDecoder().decode(Value.self, from: Data(json.utf8))
    }

    /// One definitions, one clinical record and one task member, in capture order.
    private static func file() throws -> FrozenExportFile {
        let header = ExportMembership.Header(
            studyID: study,
            id: capture,
            projectionSeed: seed,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: try decode(#"{"tasksAndQuestionnaires":true,"allMeasurements":true,"clinicalDocuments":false}"#),
            subjectOwners: nil
        )
        var file = try FrozenExportFile(snapshot: header, outputCount: 1)
        try file.append(
            definitions: projection([#"{"fullUrl":"urn:uuid:plan","resource":{"id":"plan","resourceType":"PlanDefinition"}}"#]),
            publication: publication,
            revision: 1,
            originalQuestionnaires: [component: questionnaire]
        )
        let output: StudyDataQuery.Output = try decode("""
            {"nodeID":"\(node)","eventID":"\(UUID())","sourceID":"\(UUID())","enrollmentID":"\(enrollment)",
            "participantID":"\(UUID())","recordID":"\(UUID())","outputBindingID":"\(UUID())","fullURL":"urn:uuid:observation",
            "receivedAt":0,"isCurrent":true}
            """)
        let record = StudyDataExportStore.ProjectedRecord(
            id: capture,
            projection: try projection([
                #"{"fullUrl":"urn:uuid:observation","resource":{"id":"o1","resourceType":"Observation","subject":{"reference":"urn:uuid:patient"}}}"#,
                #"{"fullUrl":"urn:uuid:patient","resource":{"id":"p1","resourceType":"Patient"}}"#
            ]),
            outputs: [try decode(#"{"fullUrl":"urn:uuid:observation","isCurrent":true,"sourceProfiles":["profile"]}"#)],
            sourceRepository: nil
        )
        try file.append(clinical: record, outputs: [output], header: header) { $0 == node ? [1] : [] }
        let task: TaskExportMember = try decode("""
            {"occurrence":"occurrence-1","participant":"\(UUID())","enrollment":"\(enrollment)","schedule":"\(UUID())",
            "instrument":{"studyID":"\(study)","publicationID":"\(UUID())","revision":1,"artifactID":"\(UUID())",
            "componentID":"\(component)","baseLanguage":"en","sha256":"digest"},
            "assignedAt":0,"window":{"start":0},"status":"ready","excused":false,"lastModified":0,"identityHash":"hash"}
            """)
        // The task refers to the record's patient address, which belongs to another member and stays absolute.
        let entry = #"{"fullUrl":"urn:uuid:task","resource":{"for":{"reference":"urn:uuid:patient"},"id":"t1","resourceType":"Task"}}"#
        try file.append(task: task, projection: projection([entry]))
        return file
    }

    static func render(_ file: inout FrozenExportFile) async throws -> Data {
        let storage = ObjectStorageService(provider: InMemoryObjectStorageProvider())
        let sink = try StudyExportArchiveSink(storage: storage, jobID: UUID())
        try await file.writeArchive(to: sink)
        let content = try await sink.finish()
        return try await Data(collecting: content.download(from: storage), upTo: 1_048_576)
    }

    private static func forged(definitions: Bool, byteCount: Int = 0) -> Components.Schemas.FrozenExportMember {
        .init(
            line: 4,
            kind: definitions ? .definitions : .task,
            bundleId: "forged",
            versions: [],
            outputs: [],
            sha256: "forged",
            byteCount: byteCount,
            publicationRevisions: [1]
        )
    }

    private static func requireRenderFailure(_ file: inout FrozenExportFile) async {
        do {
            _ = try await render(&file)
            Issue.record("Rendered an index that disagrees with its spools")
        } catch {
            #expect((error as? ServerError)?.detail == ServerError.unexpectedError.detail)
        }
    }

    @Test
    func rendersEachMemberKindToExactArchiveFiles() async throws {
        var file = try Self.file()
        let bytes = try await Self.render(&file)
        let entries = try TarArchiveFixture.extract(bytes).entries
        let component = Self.component.uuidString.lowercased()
        #expect(entries.map(\.path) == [
            "definitions/1/publication-1.json", "definitions/2/questionnaire-1-\(component).json",
            "data/Observation/part-1-3.ndjson", "data/Patient/part-1-4.ndjson", "data/Task/part-1-5.ndjson",
            "clinical-membership.ndjson", "omission-counts.ndjson", "codebook.json", "manifest.json"
        ])
        let files = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, String(decoding: $0.bytes, as: UTF8.self)) })
        let plan = #"{"fullUrl":"urn:uuid:plan","resource":{"id":"plan","resourceType":"PlanDefinition"}}"#
        #expect(files["definitions/1/publication-1.json"] == #"{"entry":["# + plan + #"],"resourceType":"Bundle","type":"collection"}"#)
        #expect(files["definitions/2/questionnaire-1-\(component).json"] == String(decoding: Self.questionnaire, as: UTF8.self))
        // Rewritten references are written in Grove's canonical form, which does not escape the slash.
        let observation = #"{"id":"o1","resourceType":"Observation","subject":{"reference":"Patient/p1"}}"#
        #expect(files["data/Observation/part-1-3.ndjson"] == observation + "\n")
        #expect(files["data/Patient/part-1-4.ndjson"] == #"{"id":"p1","resourceType":"Patient"}"# + "\n")
        #expect(files["data/Task/part-1-5.ndjson"] == #"{"for":{"reference":"urn:uuid:patient"},"id":"t1","resourceType":"Task"}"# + "\n")
        let version = FHIRValidationClient.digest(Data("\(Self.study.uuidString)/\(Self.node.uuidString)".utf8))
        #expect(files["clinical-membership.ndjson"] == """
            {"isCurrent":true,"publicationRevisions":[1],"resource":"Observation/o1","sourceProfiles":["profile"],"version":"\(version)"}

            """)
        #expect(files["omission-counts.ndjson"]?.isEmpty == true)

        var again = try Self.file()
        let second = try await Self.render(&again)
        #expect(second == bytes)
    }

    @Test
    func definitionLengthsMustFillThePayloadExactly() throws {
        try FrozenExportFile.requireDefinitionLengths([3, 4], fill: 7)
        for (lengths, payload) in [([3, 4], UInt64(6)), ([3, 4], 8), ([3, 0, 4], 7), ([3, -1, 5], 7), ([Int.max], 7), ([], 1)] {
            #expect(throws: ServerError.self) { try FrozenExportFile.requireDefinitionLengths(lengths, fill: payload) }
        }
    }

    @Test
    func rejectsIndexEntriesThatDisagreeWithTheSpools() async throws {
        // A definitions byte past the payload spool. Without the range guard the archive writer would hit the end of its source.
        var past = try Self.file()
        try past.appendIndex(.init(member: Self.forged(definitions: true, byteCount: 1)), payloadEnd: { $0 + 1 })
        await Self.requireRenderFailure(&past)
        // A payload end below the previous member's end.
        var below = try Self.file()
        let span = StudyExportFHIRIndex.Member(count: 0, end: try below.entryIndex.offset())
        try below.appendIndex(.init(member: Self.forged(definitions: false), descriptors: span), payloadEnd: { $0 - 1 })
        await Self.requireRenderFailure(&below)
        let forged: [(FrozenExportFile) throws -> StudyExportRecordIndex.Entry] = [
            // A task member without its descriptor span.
            { _ in .init(member: Self.forged(definitions: false)) },
            // A span that ends past the descriptor spool.
            { file in .init(member: Self.forged(definitions: false), descriptors: .init(count: 0, end: try file.entryIndex.offset() + 1)) },
            // A span that claims a descriptor the spool does not hold.
            { file in .init(member: Self.forged(definitions: false), descriptors: .init(count: 1, end: try file.entryIndex.offset())) },
            // A definitions length without payload bytes.
            { _ in .init(member: Self.forged(definitions: true, byteCount: 1)) }
        ]
        for entry in forged {
            var file = try Self.file()
            try file.appendIndex(entry(file))
            await Self.requireRenderFailure(&file)
        }
        // A descriptor after the last member.
        var file = try Self.file()
        let value = try StudyProjectionJSON.readResult(Data(#"{"fullUrl":"urn:uuid:x","resource":{"id":"x","resourceType":"Patient"}}"#.utf8))
        try file.entryIndex.append(.init(value, byteCount: 1))
        await Self.requireRenderFailure(&file)
    }
}


extension FrozenExportFileTests {
    /// The row form the archive used before membership rows were assembled from spooled revisions.
    private struct EncodedRow: Encodable {
        let resource: String
        let version: String
        let isCurrent: Bool
        let sourceProfiles: [String]
        let publicationRevisions: [Int]
    }

    @Test
    func membershipRowsMatchTheEncodedRowForm() async throws {
        let header = ExportMembership.Header(
            studyID: Self.study,
            id: Self.capture,
            projectionSeed: Self.seed,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: try Self.decode(#"{"tasksAndQuestionnaires":false,"allMeasurements":true,"clinicalDocuments":false}"#),
            subjectOwners: nil
        )
        var file = try FrozenExportFile(snapshot: header, outputCount: 2)
        let nodes = [UUID(), UUID()]
        let profiles = [["https://example.org/fhir/StructureDefinition/a", "b/c"], []]
        let outputs: [StudyDataQuery.Output] = try nodes.enumerated().map { index, node in
            try Self.decode("""
                {"nodeID":"\(node)","eventID":"\(UUID())","sourceID":"\(UUID())","enrollmentID":"\(Self.enrollment)",
                "participantID":"\(UUID())","recordID":"\(UUID())","outputBindingID":"\(UUID())","fullURL":"urn:uuid:o\(index)",
                "receivedAt":0,"isCurrent":\(index == 0)}
                """)
        }
        let record = StudyDataExportStore.ProjectedRecord(
            id: Self.capture,
            projection: try Self.projection((0..<2).map { #"{"fullUrl":"urn:uuid:o\#($0)","resource":{"id":"o\#($0)","resourceType":"Observation"}}"# }),
            outputs: try (0..<2).map { index in
                try Self.decode(#"{"fullUrl":"urn:uuid:o\#(index)","isCurrent":\#(index == 0),"sourceProfiles":\#(String(decoding: JSONEncoder().encode(profiles[index]), as: UTF8.self))}"#)
            },
            sourceRepository: nil
        )
        let revisions = [nodes[0]: [1, 64, 65, 130], nodes[1]: [2]]
        try file.append(clinical: record, outputs: outputs, header: header) { revisions[$0] ?? [] }
        let entries = try TarArchiveFixture.extract(try await Self.render(&file)).entries
        let membership = try #require(entries.first { $0.path == "clinical-membership.ndjson" })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let expected = try nodes.enumerated().reduce(into: Data()) { bytes, element in
            let (index, node) = element
            bytes.append(try encoder.encode(EncodedRow(
                resource: "Observation/o\(index)",
                version: FHIRValidationClient.digest(Data("\(Self.study.uuidString)/\(node.uuidString)".utf8)),
                isCurrent: index == 0,
                sourceProfiles: profiles[index],
                publicationRevisions: revisions[node] ?? []
            )))
            bytes.append(0x0A)
        }
        #expect(membership.bytes == expected)
    }
}


extension FrozenExportFileTests {
    @Test
    func revisionSetRefusesRevisionsAboveItsBound() throws {
        var revisions = StudyExportClinicalRecord.Revisions()
        try revisions.insert(1)
        try revisions.insert(StudyExportClinicalRecord.Revisions.maximumRevision)
        #expect(revisions.sorted == [1, StudyExportClinicalRecord.Revisions.maximumRevision])
        #expect { try revisions.insert(StudyExportClinicalRecord.Revisions.maximumRevision + 1) } throws: { error in
            (error as? ServerError)?.title == "Export Revision Limit Exceeded"
        }
        #expect(throws: ServerError.self) { try revisions.insert(0) }
        #expect(revisions.sorted == [1, StudyExportClinicalRecord.Revisions.maximumRevision])
    }
}
