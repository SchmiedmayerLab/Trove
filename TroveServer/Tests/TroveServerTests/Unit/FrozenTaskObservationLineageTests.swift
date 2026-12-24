// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import Testing
@testable import TroveServer


struct FrozenTaskObservationLineageTests {
    private typealias Membership = FrozenTaskObservationLineage.Membership

    private static let completion = "E8776211-6C06-4CD9-9BD9-A3EBA4EBE2AB"
    private static let reference = "QuestionnaireResponse/e8776211-6c06-4cd9-9bd9-a3eba4ebe2ab/_history/27"

    private static func membership(_ replacement: (String, Any)? = nil) throws -> Membership {
        var fields: [String: Any] = [
            "occurrence": "test-occurrence",
            "completion": completion,
            "version": 27,
            "enrollment": "68461FD3-C9FA-4065-A605-3DE0C21011D8",
            "participant": "29DB841E-1DB4-4352-A0DF-8B3274509BAC",
            "study": "F72429DC-2895-42BF-880A-0A84DFBB9858",
            "publication": "7F29BC2A-5124-4E49-9455-1C43A431C8D8",
            "revision": 4,
            "consent": "C722017F-A490-4EF0-9064-9F408B8729EF",
            "evidenceHashes": ["receipt-hash", "session-hash"]
        ]
        if let (key, value) = replacement { fields[key] = value }
        return try JSONDecoder().decode(Membership.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @Test
    func linksOnlyTheExactAuthorizedFrozenResponse() throws {
        let expected = try Self.membership()
        #expect(try expected.reference(to: nil) == nil)
        #expect(try expected.reference(to: Self.membership()) == Self.reference)
        let changes: [(String, Any)] = [
            ("version", 28),
            ("completion", UUID().uuidString),
            ("enrollment", UUID().uuidString),
            ("participant", UUID().uuidString),
            ("study", UUID().uuidString),
            ("publication", UUID().uuidString),
            ("consent", UUID().uuidString),
            ("evidenceHashes", ["different-receipt", "session-hash"])
        ]
        for change in changes {
            let other = try Self.membership(change)
            #expect(throws: ServerError.self) { try expected.reference(to: other) }
        }
    }

    @Test
    func retainsOriginWithoutAResponseReference() throws {
        let privateOrigin = try StudyExportClinicalRecord.taskSource(responseReference: nil)
        #expect(privateOrigin["role"]?.string == "source")
        #expect(privateOrigin["what"]?["type"]?.string == "QuestionnaireResponse")
        #expect(privateOrigin["what"]?["reference"] == nil)
        #expect(privateOrigin["what"]?["identifier"] == nil)
        let linked = try StudyExportClinicalRecord.taskSource(responseReference: Self.reference)
        #expect(linked["what"]?["reference"]?.string == Self.reference)
    }

    @Test
    func keepsPressurePanelWithoutProducerResponseOrWriterReferences() throws {
        let bytes = Data(#"""
        {"resourceType":"Observation","identifier":[{"value":"internal"}],"device":{"reference":"urn:writer"},
        "extension":[{"url":"http://hl7.org/fhir/StructureDefinition/observation-gatewayDevice","valueReference":{"reference":"urn:writer"}},
        {"url":"https://grovealliance.org/fhir/mobile/StructureDefinition/grove-recording-method","valueCoding":{"code":"manual-entry"}}],
        "derivedFrom":[{"reference":"urn:response"}],"component":[{"valueQuantity":{"value":118}},{"valueQuantity":{"value":76}}]}
        """#.utf8)
        let address = "urn:pressure"
        let projected = try StudyPointResourceProjection(
            resources: [address: StudyProjectionJSON.readResult(bytes)],
            subject: BusinessIdentifier(system: "urn:fixture:patient", value: "study-subject"),
            outputs: [address],
            recordingURLs: [:],
            receivesDeviceUnitIdentifiers: false,
            filtersClinicalOutputs: true,
            withholdsTaskWriter: true
        ).resource(at: address)
        #expect(projected["identifier"] == nil)
        #expect(projected["device"] == nil)
        #expect(projected["derivedFrom"] == nil)
        #expect(projected["extension"]?.array?.count == 1)
        #expect(projected["component"]?.array?.count == 2)
    }

    @Test
    func archiveResourceWriterKeepsTheVersionedReferenceAcrossPartitions() async throws {
        let id = "f00c197b-1688-452e-8c99-886307145c43"
        let address = "urn:uuid:" + id
        var resource = try ["resourceType": StudyProjectionJSON.string("Observation"), "id": .string(id)]
        try FrozenTaskObservationLineage.link(nil, in: &resource)
        #expect(resource["derivedFrom"] == nil)
        try FrozenTaskObservationLineage.link(Self.reference, in: &resource)
        #expect(throws: ServerError.self) { try FrozenTaskObservationLineage.link(Self.reference, in: &resource) }

        let entry = try StudyProjectionJSON.object(["fullUrl": .string(address), "resource": .object(resource)])
        let payload = try entry.encoded()
        let spool = try StudyExportArchiveContents.openSpool()
        defer { try? spool.close() }
        try spool.write(contentsOf: payload)
        try spool.seek(toOffset: 0)
        let descriptor = try StudyExportFHIRResources.Entry(entry, byteCount: payload.count)
        var result = Data()
        _ = try await StudyExportResourceWriter.write(descriptor, from: spool, target: { _ in nil }) { result.append($0) }
        let observation = try StudyProjectionJSON.readResult(result)
        #expect(observation["derivedFrom"]?.array?.first?["reference"]?.string == Self.reference)
    }
}
