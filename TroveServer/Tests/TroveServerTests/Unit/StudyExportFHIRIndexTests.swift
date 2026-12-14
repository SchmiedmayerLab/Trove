// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct StudyExportFHIRIndexTests {
    private typealias Descriptor = StudyExportFHIRResources.Entry

    private func resource(_ id: String, address: String, reference: String = "#contained") throws -> (Descriptor, Data) {
        let value = try StudyProjectionJSON.object([
            "fullUrl": .string(address),
            "resource": .object(["resourceType": .string("Observation"), "id": .string(id), "subject": .object(["reference": .string(reference)])])
        ])
        let bytes = try value.encoded()
        return try (Descriptor(value, byteCount: bytes.count), bytes)
    }

    @Test
    func rewritesForwardReferencesAcrossBatchesAndStartsEachMemberEmpty() async throws {
        let index = try StudyExportFHIRIndex()
        let shared = "urn:uuid:shared"
        let (first, firstBytes) = try resource("one", address: shared, reference: "urn:uuid:last")
        try index.append(first)
        var payloadBytes = UInt64(firstBytes.count)
        for ordinal in 1...64 {
            let address = ordinal == 64 ? "urn:uuid:last" : "urn:uuid:fixture-\(ordinal)"
            let (entry, bytes) = try resource("entry-\(ordinal)", address: address)
            try index.append(entry)
            payloadBytes += UInt64(bytes.count)
        }
        let firstEnd = try index.offset()
        let (second, secondBytes) = try resource("two", address: shared, reference: "urn:uuid:last")
        try index.append(second)
        let end = try index.rewind()
        try await StudyExportFHIRIndex.References.with(index, member: .init(count: 65, end: firstEnd), payloadBytes: payloadBytes) { references in
            let descriptor = try #require(try index.next(through: firstEnd))
            let line = try await StudyExportResourceWriterTests.line(descriptor, payload: firstBytes, target: references.target(for:))
            #expect(try StudyProjectionJSON.readResult(line)["subject"]?["reference"]?.string == "Observation/entry-64")
            #expect(try await references.target(for: shared) == "Observation/one")
        }
        try index.seek(to: firstEnd)
        try await StudyExportFHIRIndex.References.with(index, member: .init(count: 1, end: end), payloadBytes: UInt64(secondBytes.count)) { refs in
            let descriptor = try #require(try index.next(through: end))
            let line = try await StudyExportResourceWriterTests.line(descriptor, payload: secondBytes, target: refs.target(for:))
            #expect(try StudyProjectionJSON.readResult(line)["subject"]?["reference"]?.string == "urn:uuid:last")
            #expect(try await refs.target(for: shared) == "Observation/two")
        }
    }

    @Test
    func rejectsDuplicateAddressesInOneMember() async throws {
        let index = try StudyExportFHIRIndex()
        let (entry, bytes) = try resource("one", address: "urn:uuid:one")
        try index.append(entry)
        try index.append(entry)
        let end = try index.rewind()
        let error = await #expect(throws: ServerError.self) {
            try await StudyExportFHIRIndex.References.with(index, member: .init(count: 2, end: end), payloadBytes: UInt64(2 * bytes.count)) { _ in
                Issue.record("Rendered a duplicate address")
            }
        }
        #expect(error?.status == FHIRValidationClient.invalid.status)
    }

    @Test
    func rejectsFrameLengthsBeforeReadingTheirBodies() throws {
        let file = try StudyExportArchiveContents.openSpool()
        let index = StudyExportFHIRIndex(file: file)
        let (entry, _) = try resource("one", address: "urn:uuid:one")
        try index.append(entry)
        let firstEnd = try index.offset()
        try index.append(entry)
        let end = try index.rewind()
        // The frame fits physically in the spool, but its body crosses the member boundary.
        #expect(throws: ServerError.self) { try index.next(through: firstEnd - 1) }
        #expect(try file.offset() == 8)
        try index.seek(to: 0)
        #expect(throws: ServerError.self) { try index.next(through: 7) }
        #expect(try file.offset() == 0)
        // This claimed length fits in the file but exceeds every descriptor the writer encoded.
        for length in [firstEnd, UInt64.max, 0] {
            try index.seek(to: 0)
            var header = length.bigEndian
            try file.write(contentsOf: withUnsafeBytes(of: &header) { Data($0) })
            try index.seek(to: 0)
            #expect(throws: ServerError.self) { try index.next(through: end) }
            #expect(try file.offset() == 8)
        }
        try file.truncate(atOffset: end - 1)
        #expect(throws: ServerError.self) { try index.rewind() }
    }

    @Test
    func rejectsMovedMemberAndPayloadBoundariesBeforeRendering() async throws {
        let index = try StudyExportFHIRIndex()
        let (first, bytes) = try resource("one", address: "urn:uuid:one")
        try index.append(first)
        let boundary = try index.offset()
        let (second, _) = try resource("two", address: "urn:uuid:two")
        try index.append(second)
        let end = try index.rewind()
        let size = UInt64(bytes.count)
        // (0, boundary, 0) differs from a valid empty member only in its end offset.
        let cases = [
            (UInt64(2), boundary, 2 * size), (1, end, size), (0, boundary, size), (0, boundary, 0),
            (1, boundary, size - 1), (1, boundary, size + 1), (2, end + 9, 2 * size)
        ]
        for (count, limit, payload) in cases {
            try index.seek(to: 0)
            await #expect(throws: ServerError.self) {
                try await StudyExportFHIRIndex.References.with(index, member: .init(count: count, end: limit), payloadBytes: payload) { _ in
                    Issue.record("Rendered a member with inconsistent boundaries")
                }
            }
        }
        try index.seek(to: 0)
        #expect(throws: ServerError.self) { try index.next(through: end + 1) }
        #expect(try index.offset() == 0)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(StudyExportFHIRIndex.Member.self, from: Data(#"{"count":-1,"end":0}"#.utf8))
        }
    }

    @Test
    func rejectsShiftedDescriptorLengthsWithAnUnchangedMemberTotal() async throws {
        let index = try StudyExportFHIRIndex()
        let payloads = try StudyExportArchiveContents.openSpool()
        defer { try? payloads.close() }
        let (_, firstBytes) = try resource("one", address: "urn:uuid:one")
        let (_, secondBytes) = try resource("two", address: "urn:uuid:two")
        // Valid frames whose lengths move one byte from the second payload to the first.
        try index.append(Descriptor(StudyProjectionJSON.readResult(firstBytes), byteCount: firstBytes.count + 1))
        try index.append(Descriptor(StudyProjectionJSON.readResult(secondBytes), byteCount: secondBytes.count - 1))
        try payloads.write(contentsOf: firstBytes + secondBytes)
        try payloads.seek(toOffset: 0)
        let end = try index.rewind()
        let total = UInt64(firstBytes.count + secondBytes.count)
        try await StudyExportFHIRIndex.References.with(index, member: .init(count: 2, end: end), payloadBytes: total) { references in
            let descriptor = try #require(try index.next(through: end))
            try descriptor.requirePayload(in: payloads, through: total)
            // The shifted payload is no longer one JSON object, so the writer rejects it before writing any line.
            var written = Data()
            await #expect(throws: ServerError.self) {
                _ = try await StudyExportResourceWriter.write(descriptor, from: payloads, target: references.target(for:)) { written.append($0) }
            }
            #expect(written.isEmpty)
        }
    }

    @Test
    func rejectsInvalidPayloadLengthsBeforeReadingFollowingBytes() throws {
        let file = try StudyExportArchiveContents.openSpool()
        defer { try? file.close() }
        try file.write(contentsOf: Data(repeating: 1, count: 32))
        try file.seek(toOffset: 8)
        let value = try StudyProjectionJSON.object([
            "fullUrl": .string("urn:uuid:one"), "resource": .object(["resourceType": .string("Observation"), "id": .string("one")])
        ])
        for count in [-1, 0, 9, Int.max] {
            let descriptor = try Descriptor(value, byteCount: count)
            #expect(throws: ServerError.self) { try descriptor.requirePayload(in: file, through: 16) }
            #expect(try file.offset() == 8)
        }
        try Descriptor(value, byteCount: 8).requirePayload(in: file, through: 16)
        #expect(try file.offset() == 8)
    }

    @Test
    func cancellationBeforeOrDuringMemberRenderPropagates() async throws {
        let index = try StudyExportFHIRIndex()
        let (descriptor, bytes) = try resource("one", address: "urn:uuid:one")
        try index.append(descriptor)
        let end = try index.rewind()
        let member = StudyExportFHIRIndex.Member(count: 1, end: end)
        let task = Task {
            try await StudyExportFHIRIndex.References.with(index, member: member, payloadBytes: UInt64(bytes.count)) { refs in
                let target = try await refs.target(for: descriptor.address)
                #expect(target == descriptor.target)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        try index.seek(to: 0)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await StudyExportFHIRIndex.References.with(index, member: member, payloadBytes: UInt64(bytes.count)) { _ in
                Issue.record("Rendered a member after cancellation")
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try index.offset() == 0)
        try await StudyExportFHIRIndex.References.with(index, member: member, payloadBytes: UInt64(bytes.count)) { refs in
            let target = try await refs.target(for: descriptor.address)
            #expect(target == descriptor.target)
        }
    }
}
