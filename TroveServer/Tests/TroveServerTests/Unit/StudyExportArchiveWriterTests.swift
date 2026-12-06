// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct StudyExportArchiveWriterTests {
    private struct Manifest: Decodable {
        struct File: Decodable {
            let path: String
            let byteCount: UInt64
            let sha256: String
        }

        let files: [File]
    }

    @Test
    @MainActor
    func reproducibleArchivePreservesCallerOrderAndHashesExactBytes() async throws {
        let first = try await fixture(readSize: 1)
        let second = try await fixture(readSize: StudyExportArchiveWriter.chunkSize)
        #expect(first.bytes == second.bytes)
        #expect(first.receipt == second.receipt)
        #expect(first.receipt.byteCount == first.bytes.count)
        #expect(first.receipt.manifest.path == "manifest.json")
        #expect(first.receipt.manifest.byteCount == 2)
        #expect(first.receipt.manifest.sha256 == "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a")
        #expect(path(in: first.bytes, offset: 0) == "data/Task/part-2-1.ndjson")
        #expect(path(in: first.bytes, offset: 1024) == "data/Task/part-1-2.ndjson")
        #expect(path(in: first.bytes, offset: 2048) == "definitions/3/study.json")
        #expect(path(in: first.bytes, offset: 3072) == "codebook.json")
        #expect(path(in: first.bytes, offset: 4096) == "manifest.json")
        #expect(first.bytes.suffix(1024) == Data(count: 1024))
    }

    @Test
    func streamsLongUnicodePathsAndReadsAtMostOneChunk() async throws {
        let path = String(repeating: "é", count: 50) + " study.json"
        let size = 2 * StudyExportArchiveWriter.chunkSize
        var remaining = size
        var reads: [Int] = []
        var writes: [Int] = []
        var headers = Data()
        var writer = StudyExportArchiveWriter { chunk in
            if writes.isEmpty { headers = chunk }
            writes.append(chunk.count)
        }
        let file = try await writer.append(.definition(filename: path), byteCount: UInt64(size)) { limit in
            reads.append(limit)
            let count = min(limit, remaining)
            remaining -= count
            return Data(count: count)
        }
        #expect(file.path == "definitions/1/\(path)")
        #expect(file.byteCount == size)
        #expect(reads == [StudyExportArchiveWriter.chunkSize, StudyExportArchiveWriter.chunkSize, 1])
        #expect(writes == [1536, StudyExportArchiveWriter.chunkSize, StudyExportArchiveWriter.chunkSize])
        #expect(headers[156] == UInt8(ascii: "x"))
        #expect(String(decoding: headers[512..<1024].prefix { $0 != 0 }, as: UTF8.self).hasSuffix(" path=\(file.path)\n"))
    }

    @Test
    func representsLargeFileSizesWithoutBufferingTheBody() async throws {
        var headers = Data()
        var writer = StudyExportArchiveWriter { headers.append($0) }
        await #expect(throws: StudyExportArchiveWriter.Failure.unexpectedEndOfSource) {
            _ = try await writer.append(.ndjson(type: "Observation", part: 1), byteCount: 8_589_934_592) { _ in Data() }
        }
        #expect(headers.count == 1536)
        #expect(String(decoding: headers[512..<532], as: UTF8.self) == "19 size=8589934592\n\0")
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidState) {
            _ = try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
    }

    @Test
    func rejectsUnsafePathsBeforeWriting() async throws {
        var writeCount = 0
        var writer = StudyExportArchiveWriter { _ in writeCount += 1 }
        let invalidPaths = [
            "", ".", "..", "/root", "../study", "a/study.json", "one/\u{0301}two", "one\\study",
            "study.", "study ", "one\nstudy", "one\u{0000}study", "one\u{007F}study",
            "a:b", "a<b", "a>b", "a\"b", "a|b", "a?b", "a*b",
            "con.json", "PRN", "AuX.txt", "NUL .json", "COM9.json", "lpt².json", "CONOUT$.txt",
            String(repeating: "a", count: 256), String(repeating: "界", count: 86), String(repeating: "é", count: 86)
        ]
        for path in invalidPaths {
            await #expect(throws: StudyExportArchiveWriter.Failure.invalidPath) {
                _ = try await writer.append(.definition(filename: path), byteCount: 0, read: bytes(Data()))
            }
        }
        for type in ["one/\u{0301}two", "task", "TASK", "observation", "MedicationKnowledge", "measurement-selectors"] {
            await #expect(throws: StudyExportArchiveWriter.Failure.invalidPath) {
                _ = try await writer.append(.ndjson(type: type, part: 1), byteCount: 0, read: bytes(Data()))
            }
        }
        for selector in ["", String(repeating: "a", count: 256)] {
            await #expect(throws: StudyExportArchiveWriter.Failure.invalidPath) {
                _ = try await writer.append(.measurementNDJSON(selector: selector, part: 1), byteCount: 0, read: bytes(Data()))
            }
        }
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidPartNumber) {
            _ = try await writer.append(.ndjson(type: "Task", part: 0), byteCount: 0, read: bytes(Data()))
        }
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidPartNumber) {
            _ = try await writer.append(.measurementNDJSON(selector: "steps", part: 0), byteCount: 0, read: bytes(Data()))
        }
        #expect(writeCount == 0)
    }
}


extension StudyExportArchiveWriterTests {
    @Test
    func preservesAcceptedResourceDepthInsideBundle() async throws {
        let wrap = String(repeating: "{\"item\":", count: 63)
        let end = String(repeating: "}", count: 63)
        let resource = "{\"resourceType\":\"QuestionnaireResponse\",\"id\":\"deep\",\"item\":\(wrap)0\(end)}"
        _ = try StudyProjectionJSON.readResult(Data(resource.utf8))
        let bundle = """
            {"resourceType":"Bundle","type":"collection","entry":[{"fullUrl":"urn:uuid:deep","resource":\(resource)}]}
            """
        let resources = try await ArchiveBundleFixture.resources(in: Data(bundle.utf8))
        let emitted = try #require(resources.first)
        #expect(emitted.id == "deep")
        _ = try StudyProjectionJSON.readResult(emitted.bytes)
    }

    @Test
    func rollsTypedPartitionsAndPreservesRelativeFHIRReferences() async throws {
        var bytesWritten = Data()
        let empty = Data("{}".utf8)
        var archive = try await StudyExportArchiveContents(capture: bytes(empty)) { bytesWritten.append($0) }
        var partitions = StudyExportFHIRPartitions(partTarget: 24)
        let one = Data("""
            {"resourceType":"Bundle","type":"collection","entry":[
              {"fullUrl":"urn:uuid:x","resource":{"resourceType":"Observation","id":"one","valueQuantity":{"value":1.20},
                "device":{"reference":"urn:uuid:y"}}},
              {"fullUrl":"urn:uuid:y","resource":{"resourceType":"Device","id":"example"}}
            ]}
            """.utf8)
        let two = Data("""
            {"resourceType":"Bundle","type":"collection","entry":[
              {"fullUrl":"urn:uuid:z","resource":{"resourceType":"Observation","id":"two","valueInteger":2}}
            ]}
            """.utf8)
        for bundle in [one, two] {
            for resource in try await ArchiveBundleFixture.resources(in: bundle) {
                try await partitions.append(byteCount: resource.bytes.count, type: resource.type, to: &archive) { try $0(resource.bytes) }
            }
        }
        try await partitions.finish(to: &archive)
        _ = try await archive.finish(codebookByteCount: UInt64(empty.count), readCodebook: bytes(empty))
        let entries = try TarArchiveFixture.extract(bytesWritten).entries
        #expect(entries.map(\.path) == [
            "data/Observation/part-1-1.ndjson", "data/Device/part-1-2.ndjson", "data/Observation/part-2-3.ndjson",
            "codebook.json", "manifest.json"
        ])
        let first = try #require(entries.first)
        let observation = String(decoding: first.bytes, as: UTF8.self)
        let resource = try StudyProjectionJSON.readResult(first.bytes)
        #expect(resource["device"]?["reference"]?.string == "Device/example")
        #expect(observation.contains(#""value":1.20"#))
        #expect(observation.last == "\n")
    }

    @Test
    func streamsOnePartitionWithExactlyOneLineBreakPerResource() async throws {
        var archiveBytes = Data()
        let header = Data(#"{"scope":"collection"}"#.utf8)
        var archive = try await StudyExportArchiveContents(capture: bytes(header)) { archiveBytes.append($0) }
        try await archive.appendNDJSON(.ndjson(type: "Device", part: 1)) { nil }
        let first = #"{"resourceType":"Observation","id":"a"}"#
        let second = #"{"resourceType":"Observation","id":"b"}"#
        var lines = [first, second].makeIterator()
        try await archive.appendNDJSON(.ndjson(type: "Observation", part: 1)) {
            lines.next().map { Data($0.utf8) }
        }
        let codebook = Data(#"{"Observation":"Measurement"}"#.utf8)
        _ = try await archive.finish(codebookByteCount: UInt64(codebook.count), readCodebook: bytes(codebook))
        let entries = try TarArchiveFixture.extract(archiveBytes).entries
        #expect(entries.map(\.path) == ["data/Observation/part-1-1.ndjson", "codebook.json", "manifest.json"])
        let part = try #require(entries.first)
        #expect(part.bytes == Data("\(first)\n\(second)\n".utf8))
    }

    @Test
    func spooledManifestListsAllMembersAndTheirExactDigests() async throws {
        var archiveBytes = Data()
        let header = Data(#"{"capturedAt":"2026-12-01T18:00:00.123456Z"}"#.utf8)
        var archive = try await StudyExportArchiveContents(capture: bytes(header)) { archiveBytes.append($0) }
        let observation = Data("{\"resourceType\":\"Observation\"}\n".utf8)
        for part in 1...800 {
            try await archive.append(.ndjson(type: "Observation", part: UInt64(part)), byteCount: UInt64(observation.count), read: bytes(observation))
        }
        let codebook = Data(#"{"Observation":"Measurement"}"#.utf8)
        let receipt = try await archive.finish(codebookByteCount: UInt64(codebook.count), readCodebook: bytes(codebook))
        #expect(receipt.manifest.byteCount > StudyExportArchiveWriter.chunkSize)
        let extracted = try TarArchiveFixture.extract(archiveBytes)
        #expect(extracted.sha256 == receipt.sha256)
        let entry = try #require(extracted.entries.last)
        #expect(entry.path == "manifest.json")
        #expect(entry.sha256 == receipt.manifest.sha256)
        let manifest = try JSONDecoder().decode(Manifest.self, from: entry.bytes)
        #expect(manifest.files.count == 801)
        #expect(manifest.files.map(\.path) == extracted.entries.dropLast().map(\.path))
        #expect(manifest.files.map(\.sha256) == extracted.entries.dropLast().map(\.sha256))
        #expect(manifest.files.map(\.byteCount) == extracted.entries.dropLast().map(\.byteCount))
        #expect(String(decoding: entry.bytes, as: UTF8.self).contains("2026-12-01T18:00:00.123456Z"))
    }

    @Test
    func independentReaderExtractsPAXMembersAndVerifiesDigests() async throws {
        let filename = String(repeating: "é", count: 84) + "界"
        var archiveBytes = Data()
        var writer = StudyExportArchiveWriter { archiveBytes.append($0) }
        let members: [StudyExportArchiveWriter.Member] = [
            .ndjson(type: "Task", part: 1), .ndjson(type: "Observation", part: 1), .ndjson(type: "Task", part: 1),
            .measurementNDJSON(selector: "Task", part: 1), .measurementNDJSON(selector: "task", part: 1),
            .measurementNDJSON(selector: "5461736b", part: 1),
            .measurementNDJSON(selector: String(repeating: "a", count: 255), part: 1),
            .definition(filename: "Study.json"), .definition(filename: "study.json"), .definition(filename: "Study.json"),
            .definition(filename: filename), .codebook
        ]
        var files: [StudyExportArchiveWriter.FileReceipt] = []
        let payloads = members.indices.map { Data("{\"定義\":\($0)}\n".utf8) }
        for (member, payload) in zip(members, payloads) {
            files.append(try await writer.append(member, byteCount: UInt64(payload.count), read: bytes(payload)))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let manifest = try encoder.encode(["files": files])
        let receipt = try await writer.finish(manifestByteCount: UInt64(manifest.count), readManifest: bytes(manifest))
        let longComponent = String(repeating: "61", count: 127)
        #expect(files.map(\.path) == [
            "data/Task/part-1-1.ndjson", "data/Observation/part-1-2.ndjson", "data/Task/part-1-3.ndjson",
            "data/measurement-selectors/5461736b/part-1-4.ndjson", "data/measurement-selectors/7461736b/part-1-5.ndjson",
            "data/measurement-selectors/3534363137333662/part-1-6.ndjson",
            "data/measurement-selectors/\(longComponent)/\(longComponent)/61/part-1-7.ndjson",
            "definitions/8/Study.json", "definitions/9/study.json", "definitions/10/Study.json",
            "definitions/11/\(filename)", "codebook.json"
        ])

        let extracted = try TarArchiveFixture.extract(archiveBytes)
        #expect(archiveBytes.count == receipt.byteCount)
        #expect(extracted.sha256 == receipt.sha256)
        try #require(extracted.entries.count == files.count + 1)
        let manifestEntry = try #require(extracted.entries.last)
        #expect(manifestEntry.path == "manifest.json")
        #expect(manifestEntry.path == receipt.manifest.path)
        #expect(manifestEntry.bytes == manifest)
        #expect(manifestEntry.byteCount == receipt.manifest.byteCount)
        #expect(manifestEntry.sha256 == receipt.manifest.sha256)

        let decoded = try JSONDecoder().decode(Manifest.self, from: manifestEntry.bytes)
        try #require(decoded.files.count == files.count)
        for (index, file) in decoded.files.enumerated() {
            let entry = extracted.entries[index]
            #expect(entry.path.utf8.elementsEqual(file.path.utf8))
            #expect(entry.path.utf8.elementsEqual(files[index].path.utf8))
            #expect(entry.bytes == payloads[index])
            #expect(entry.byteCount == file.byteCount && entry.byteCount == files[index].byteCount)
            #expect(entry.sha256 == file.sha256 && entry.sha256 == files[index].sha256)
        }
    }

    @Test
    func finalSinkErrorPreventsReceiptAndLeavesWriterClosed() async throws {
        enum SinkError: Error { case writeFailed }

        var writes: [Int] = []
        var writer = StudyExportArchiveWriter { chunk in
            writes.append(chunk.count)
            if chunk.count == 1024 {
                throw SinkError.writeFailed
            }
        }
        _ = try await writer.append(.codebook, byteCount: 0, read: bytes(Data()))
        await #expect(throws: SinkError.writeFailed) {
            _ = try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidState) {
            _ = try await writer.append(.definition(filename: "study.json"), byteCount: 0, read: bytes(Data()))
        }
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidState) {
            _ = try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
        #expect(writes == [512, 512, 1024])
    }

    @Test
    func cancellationDuringFinalSinkWritePreventsReceipt() async throws {
        let task = Task {
            var writer = StudyExportArchiveWriter { chunk in
                if chunk == Data(count: 1024) {
                    await Task.yield()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            _ = try await writer.append(.codebook, byteCount: 0, read: bytes(Data()))
            return try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test
    func validatesSourceLengthsAndPreventsFinishingPartialOutput() async throws {
        var oversized = StudyExportArchiveWriter { _ in }
        await #expect(throws: StudyExportArchiveWriter.Failure.sourceExceededReadSize) {
            _ = try await oversized.append(.codebook, byteCount: 1, read: bytes(Data([1, 2]), respectingLimit: false))
        }
        var trailing = StudyExportArchiveWriter { _ in }
        await #expect(throws: StudyExportArchiveWriter.Failure.trailingSourceBytes) {
            _ = try await trailing.append(.codebook, byteCount: 1, read: bytes(Data([1, 2])))
        }
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidState) {
            _ = try await trailing.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
    }

    @Test
    func enforcesOneCodebookAndOneManifest() async throws {
        var writer = StudyExportArchiveWriter { _ in }
        await #expect(throws: StudyExportArchiveWriter.Failure.missingCodebook) {
            _ = try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
        _ = try await writer.append(.codebook, byteCount: 2, read: bytes(Data("{}".utf8)))
        await #expect(throws: StudyExportArchiveWriter.Failure.duplicateCodebook) {
            _ = try await writer.append(.codebook, byteCount: 0, read: bytes(Data()))
        }
        _ = try await writer.finish(manifestByteCount: 2, readManifest: bytes(Data("{}".utf8)))
        await #expect(throws: StudyExportArchiveWriter.Failure.invalidState) {
            _ = try await writer.finish(manifestByteCount: 0, readManifest: bytes(Data()))
        }
    }

    @MainActor
    private func fixture(readSize: Int) async throws -> (bytes: Data, receipt: StudyExportArchiveWriter.Receipt) {
        let payload = Data("{}\n".utf8)
        let json = Data("{}".utf8)
        var output = Data()
        var writer = StudyExportArchiveWriter { output.append($0) }
        let part = try await writer.append(.ndjson(type: "Task", part: 2), byteCount: 3, read: bytes(payload, readSize: readSize))
        #expect(part.sha256 == "ca3d163bab055381827226140568f3bef7eaac187cebd76878e0b63e9e442356")
        _ = try await writer.append(.ndjson(type: "Task", part: 1), byteCount: 3, read: bytes(payload, readSize: readSize))
        _ = try await writer.append(.definition(filename: "study.json"), byteCount: 2, read: bytes(json, readSize: readSize))
        _ = try await writer.append(.codebook, byteCount: 2, read: bytes(json, readSize: readSize))
        let receipt = try await writer.finish(manifestByteCount: 2, readManifest: bytes(json, readSize: readSize))
        return (output, receipt)
    }

    private func path(in archive: Data, offset: Int) -> String {
        String(decoding: archive[offset..<(offset + 100)].prefix { $0 != 0 }, as: UTF8.self)
    }

    private func bytes(_ data: Data, readSize: Int = .max, respectingLimit: Bool = true) -> StudyExportArchiveWriter.Source {
        var offset = 0
        return { requested in
            let count = min(readSize, respectingLimit ? requested : .max, data.count - offset)
            defer { offset += count }
            return data[offset..<(offset + count)]
        }
    }
}
