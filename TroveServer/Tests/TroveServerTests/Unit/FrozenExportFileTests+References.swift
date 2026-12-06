// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


extension FrozenExportFileTests {
    /// A file with one task member whose projection holds `entries`.
    private static func taskFile(_ entries: [String]) throws -> FrozenExportFile {
        let header = ExportMembership.Header(
            studyID: study,
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: try decode(#"{"tasksAndQuestionnaires":true,"allMeasurements":false,"clinicalDocuments":false}"#),
            subjectOwners: nil
        )
        var file = try FrozenExportFile(snapshot: header, outputCount: 0)
        let task: TaskExportMember = try decode("""
            {"occurrence":"occurrence-1","participant":"\(UUID())","enrollment":"\(enrollment)","schedule":"\(UUID())",
            "instrument":{"studyID":"\(study)","publicationID":"\(UUID())","revision":1,"artifactID":"\(UUID())",
            "componentID":"\(UUID())","baseLanguage":"en","sha256":"digest"},
            "assignedAt":0,"window":{"start":0},"status":"ready","excused":false,"lastModified":0,"identityHash":"hash"}
            """)
        try file.append(task: task, projection: projection(entries))
        return file
    }

    private static func payloadBytes(_ entries: [String]) throws -> Int {
        try entries.reduce(0) { $0 + (try StudyProjectionJSON.readResult(Data($1.utf8)).encoded().count) }
    }

    /// Observations that each refer `count` times to a Device with a 64-character id at the short address `d`.
    private static func expandingEntries(observations: Int, references count: Int) -> [String] {
        let references = Array(repeating: #"{"reference":"d"}"#, count: count).joined(separator: ",")
        let device = #"{"fullUrl":"d","resource":{"id":"\#(String(repeating: "a", count: 64))","resourceType":"Device"}}"#
        return (1...observations).map { index in
            #"{"fullUrl":"urn:uuid:\#(index)","resource":{"derivedFrom":[\#(references)],"id":"o\#(index)","resourceType":"Observation"}}"#
        } + [device]
    }

    @Test
    func rejectsEmptyBundleEntryAddress() throws {
        #expect(throws: ServerError.self) {
            _ = try Self.taskFile([#"{"fullUrl":"","resource":{"id":"one","resourceType":"Device"}}"#])
        }
        #expect(throws: ServerError.self) {
            _ = try StudyExportFHIRResources.Entry(address: "", type: .provenance, id: "one", byteCount: 1)
        }
    }

    @Test(arguments: ["", "a/b", "a_1", "é", "\u{212A}", String(repeating: "a", count: 65)])
    func rejectsReferencedInvalidFHIRID(_ id: String) throws {
        let entries = [
            #"{"fullUrl":"urn:uuid:a","resource":{"id":"\#(id)","resourceType":"Device"}}"#,
            #"{"fullUrl":"urn:uuid:b","resource":{"device":{"reference":"urn:uuid:a"},"id":"one","resourceType":"Observation"}}"#
        ]
        #expect(throws: ServerError.self) { _ = try Self.taskFile(entries) }
        #expect(throws: ServerError.self) {
            _ = try StudyExportFHIRResources.Entry(address: "urn:uuid:a", type: .provenance, id: id, byteCount: 1)
        }
    }

    @Test
    func rejectsDifferentBundleAddressesWithSameRelativeTarget() async throws {
        var file = try Self.taskFile([
            #"{"fullUrl":"urn:uuid:a","resource":{"id":"same","resourceType":"Device"}}"#,
            #"{"fullUrl":"urn:uuid:b","resource":{"id":"same","resourceType":"Device"}}"#,
            #"{"fullUrl":"urn:uuid:c","resource":{"device":{"reference":"urn:uuid:a"},"id":"one","resourceType":"Observation"}}"#,
            #"{"fullUrl":"urn:uuid:d","resource":{"device":{"reference":"urn:uuid:b"},"id":"two","resourceType":"Observation"}}"#
        ])
        await #expect(throws: ServerError.self) { _ = try await Self.render(&file) }
    }

    @Test
    func rejectsDecodedDescriptorsThatFailTheGuards() throws {
        let valid = #"{"address":"urn:uuid:a","type":"Device","id":"one","byteCount":1}"#
        _ = try JSONDecoder().decode(StudyExportFHIRResources.Entry.self, from: Data(valid.utf8))
        for forged in [
            #"{"address":"","type":"Device","id":"one","byteCount":1}"#,
            #"{"address":"urn:uuid:a","type":"Device","id":"a/../b","byteCount":1}"#
        ] {
            #expect(throws: ServerError.self) { _ = try JSONDecoder().decode(StudyExportFHIRResources.Entry.self, from: Data(forged.utf8)) }
        }
    }

    @Test
    func rejectsSameRelativeTargetAcrossDescriptorBatches() async throws {
        // The reference table loads descriptors in batches of 64; the two Devices fall into different batches.
        let filler = (1...70).map { #"{"fullUrl":"urn:uuid:f\#($0)","resource":{"id":"f\#($0)","resourceType":"Observation"}}"# }
        var file = try Self.taskFile(
            [#"{"fullUrl":"urn:uuid:a","resource":{"id":"same","resourceType":"Device"}}"#] + filler
                + [#"{"fullUrl":"urn:uuid:b","resource":{"id":"same","resourceType":"Device"}}"#]
        )
        await #expect(throws: ServerError.self) { _ = try await Self.render(&file) }
    }

    @Test
    func boundsCombinedResourceBytesAfterReferenceExpansion() async throws {
        // Expansion within the bound renders the rewritten lines exactly.
        let within = Self.expandingEntries(observations: 2, references: 1)
        var file = try Self.taskFile(within)
        let entries = try TarArchiveFixture.extract(try await Self.render(&file)).entries
        let target = #"{"reference":"Device\/\#(String(repeating: "a", count: 64))"}"#
        let observations = (1...2).map { #"{"derivedFrom":[\#(target)],"id":"o\#($0)","resourceType":"Observation"}"# + "\n" }
        let device = #"{"id":"\#(String(repeating: "a", count: 64))","resourceType":"Device"}"# + "\n"
        let lines = try #require(entries.first { $0.path.hasPrefix("data/Observation/") })
        #expect(String(decoding: lines.bytes, as: UTF8.self) == observations.joined())
        #expect(entries.first { $0.path.hasPrefix("data/Device/") }?.bytes == Data(device.utf8))
        #expect(observations.joined().utf8.count + device.utf8.count > (try Self.payloadBytes(within)))

        // Many short references to one long target exceed twice the member's payload.
        let expanding = Self.expandingEntries(observations: 4, references: 16)
        var amplified = try Self.taskFile(expanding)
        await #expect(throws: StudyProjectionJSON.Failure.outputTooLarge) { _ = try await Self.render(&amplified) }
        #expect(FrozenExportFile.resourceBudget(payloadBytes: 10) == 20)
        #expect(FrozenExportFile.resourceBudget(payloadBytes: .max) == .max)
    }
}
