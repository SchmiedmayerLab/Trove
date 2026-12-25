// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import ModelsR4
import Testing
@testable import TroveServer


struct StudyExportResourceWriterTests {
    private typealias Descriptor = StudyExportFHIRResources.Entry

    /// The former writer: parse the whole entry, rewrite every `reference` string member and encode the resource again.
    private static func reparsed(_ entry: StudyProjectionJSON, target: (String) -> String?) throws -> Data {
        func rewrite(_ value: StudyProjectionJSON) throws -> StudyProjectionJSON {
            switch value {
            case .scalar:
                return value
            case .array(let elements):
                return .array(try elements.map(rewrite))
            case .object(let members):
                var result = members
                for (key, child) in members {
                    if key == "reference", let address = child.string, let reference = target(address) {
                        result[key] = try .string(reference)
                    } else {
                        result[key] = try rewrite(child)
                    }
                }
                return .object(result)
            }
        }
        return try rewrite(#require(entry["resource"])).encoded(maximumBytes: .max)
    }

    static func line(
        _ descriptor: StudyExportFHIRResources.Entry,
        payload: Data,
        readSize: Int = StudyExportArchiveWriter.chunkSize,
        target: (String) async throws -> String?
    ) async throws -> Data {
        let file = try StudyExportArchiveContents.openSpool()
        defer { try? file.close() }
        try file.write(contentsOf: payload)
        try file.seek(toOffset: 0)
        var line = Data()
        let count = try await StudyExportResourceWriter.write(descriptor, from: file, readSize: readSize, target: target) { line.append($0) }
        #expect(count == line.count)
        return line
    }

    private static func entries() throws -> [StudyProjectionJSON] {
        let identities = StudyDataIdentifiers(studyID: UUID())
        var context = try identities.context(enrollmentID: UUID(), endsAt: nil, recordedAt: Date(timeIntervalSince1970: 1_800_000_000))
        context.projectionIdentity = StudyProjectionIdentity(captureSeed: UUID(), event: UUID())
        let event = try StudyProjectionFixture.event()
        let enrollment = UUID()
        let grants = try (1...3).map { revision in
            try StudyPointExport.Grant(
                id: UUID(),
                outputFullURL: event.outputs[0].fullURL,
                enrollment: identities.enrollment(id: enrollment, revision: revision)
            )
        }
        let record = try StudyPointExport.build(event, grants: grants, context: context, receivesDeviceUnitIdentifiers: false)
        let projected = try (0..<record.projection.count).map(record.projection.entry)
        let unusual = try StudyProjectionJSON.object([
            "fullUrl": .string("urn:uuid:unusual"),
            "resource": .object([
                "resourceType": .string("Observation"),
                "id": .string("unusual"),
                "reference": .string("urn:uuid:unusual"),
                "note": .array([.object(["text": .string("quote \" slash / \\ backslash, {braces} [brackets] \"reference\":\"x\"")])]),
                "derivedFrom": .array([.object(["reference": .string("urn:uuid:missing")]), .string("urn:uuid:unusual")]),
                "focus": .object(["reference": .object(["reference": .string("urn:uuid:unusual")])]),
                "valueQuantity": .object(["value": .scalar(Data("1.50".utf8))]),
                "component": .array([.object(["id": .string("nested"), "resourceType": .string("Nested")])]),
                "padding": .string(String(repeating: "x", count: 70_000)),
                "escaped": .object(["reference": .scalar(Data(#""urn:uuid:unus\u0075al""#.utf8))]),
                "trailing": .scalar(Data(#""ends with \\""#.utf8)),
                "fullUrl": .string("urn:uuid:unusual"),
                "long": .object(["reference": .string(String(repeating: "r", count: 70_000))]),
                // The default encoder escapes these keys; the writer compares them after unescaping.
                "path/key": .object(["reference": .string("urn:uuid:unusual")]),
                "quote\"key": .string("value"),
                "naïve": .object(["refér": .string("urn:uuid:unusual"), "reference": .string("urn:uuid:ünïcode")])
            ])
        ])
        // A `reference` member next to the resource stays outside the line.
        let outside = try StudyProjectionJSON.object([
            "fullUrl": .string("urn:uuid:outside"),
            "reference": .string("urn:uuid:unusual"),
            "resource": .object(["resourceType": .string("Patient"), "id": .string("outside")])
        ])
        return projected + [unusual, outside]
    }

    @Test(arguments: [1, 7, StudyExportArchiveWriter.chunkSize])
    func matchesTheReparsedResourceAtEveryReadSize(readSize: Int) async throws {
        let entries = try Self.entries()
        var targets: [String: String] = [:]
        for entry in entries {
            let descriptor = try Descriptor(entry, byteCount: 0)
            targets[descriptor.address] = descriptor.target
        }
        for entry in entries {
            let bytes = try entry.encoded(maximumBytes: .max)
            let descriptor = try Descriptor(entry, byteCount: bytes.count)
            let line = try await Self.line(descriptor, payload: bytes, readSize: readSize) { targets[$0] }
            #expect(line == (try Self.reparsed(entry) { targets[$0] }))
        }
    }

    @Test
    func rewritesAReferenceUnderAnEscapedKeyAndKeepsItsBytes() async throws {
        let resource = #"{"id":"k","n\u00e4me":"\u00fc","re\u0066erence":"urn:uuid:k","resourceType":"Observation"}"#
        let payload = Data((#"{"fullUrl":"urn:uuid:k","resource":"# + resource + "}").utf8)
        let descriptor = try Descriptor(address: "urn:uuid:k", type: .observation, id: "k", byteCount: payload.count)
        let line = try await Self.line(descriptor, payload: payload) { $0 == "urn:uuid:k" ? "Observation/k" : nil }
        #expect(line == Data(#"{"id":"k","n\u00e4me":"\u00fc","re\u0066erence":"Observation\/k","resourceType":"Observation"}"#.utf8))
    }

    @Test
    func rejectsAMismatchingDescriptorOrTrailingBytes() async throws {
        let entry = try #require(try Self.entries().first)
        let bytes = try entry.encoded()
        let descriptor = try Descriptor(entry, byteCount: bytes.count)
        let wrongID = try Descriptor(address: descriptor.address, type: descriptor.type, id: "other", byteCount: bytes.count)
        let wrongAddress = try Descriptor(address: "urn:uuid:other", type: descriptor.type, id: descriptor.id, byteCount: bytes.count)
        for forged in [wrongID, wrongAddress] {
            await #expect(throws: ServerError.self) { _ = try await Self.line(forged, payload: bytes) { _ in nil } }
        }
        let trailing = try Descriptor(address: descriptor.address, type: descriptor.type, id: descriptor.id, byteCount: bytes.count + 1)
        await #expect(throws: ServerError.self) { _ = try await Self.line(trailing, payload: bytes + Data("{".utf8)) { _ in nil } }
        let malformed = [
            #"{"fullUrl":"urn:uuid:a"}{"resource":{"id":"a","resourceType":"Observation"}}"#,
            #"{"fullUrl":"urn:uuid:a","resource":{"id":"a",,"resourceType":"Observation"}}"#,
            #"{"fullUrl":"urn:uuid:a","resource":{"id":"a","resourceType":"Observation",}}"#
        ]
        for bytes in [Data([0xFF]), Data([0x0A])] {
            let payload = Data(#"{"fullUrl":"urn:uuid:a","resource":{"id":"a","k"#.utf8) + bytes + Data(#"":1,"resourceType":"Observation"}}"#.utf8)
            let forged = try Descriptor(address: "urn:uuid:a", type: .observation, id: "a", byteCount: payload.count)
            await #expect(throws: ServerError.self) { _ = try await Self.line(forged, payload: payload) { _ in nil } }
        }
        for text in malformed {
            let payload = Data(text.utf8)
            let forged = try Descriptor(address: "urn:uuid:a", type: .observation, id: "a", byteCount: payload.count)
            await #expect(throws: ServerError.self) { _ = try await Self.line(forged, payload: payload) { _ in nil } }
        }
    }
}
