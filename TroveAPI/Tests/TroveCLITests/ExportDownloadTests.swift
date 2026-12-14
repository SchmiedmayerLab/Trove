// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
import TroveAPIClient
@testable import TroveCLI


private actor ExportChunks {
    private var chunks: IndexingIterator<[ArraySlice<UInt8>]>

    init(_ chunks: [ArraySlice<UInt8>]) {
        self.chunks = chunks.makeIterator()
    }

    func next() -> ArraySlice<UInt8>? {
        chunks.next()
    }
}


private actor ExportTransport: ClientTransport {
    let manifest: Components.Schemas.FrozenExport
    let archive: HTTPBody
    let status: Int
    let encoding: String?
    let archiveContentType: String
    let metadataBody: HTTPBody?
    let metadataOperation: String
    let metadataStatus: Int
    private(set) var requests: [HTTPRequest] = []

    init(
        manifest: Components.Schemas.FrozenExport,
        archive: HTTPBody = HTTPBody(),
        status: Int = 200,
        encoding: String? = nil,
        archiveContentType: String = "application/octet-stream",
        metadataBody: HTTPBody? = nil,
        metadataOperation: String = Operations.GetStudyExport.id,
        metadataStatus: Int = 200
    ) {
        self.manifest = manifest
        self.archive = archive
        self.status = status
        self.encoding = encoding
        self.archiveContentType = archiveContentType
        self.metadataBody = metadataBody
        self.metadataOperation = metadataOperation
        self.metadataStatus = metadataStatus
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        requests.append(request)
        if operationID == metadataOperation {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let responseBody = try metadataBody ?? HTTPBody(encoder.encode(manifest))
            let headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
            return (.init(status: .init(code: metadataStatus), headerFields: headers), responseBody)
        }
        try #require(operationID == Operations.DownloadStudyExport.id)
        var headers: HTTPFields = [.contentType: archiveContentType, .cacheControl: "no-store"]
        headers[.contentEncoding] = encoding
        return (.init(status: .init(code: status), headerFields: headers), archive)
    }
}


private final class ExportDownloadFiles: Sendable {
    let study = UUID()
    let export = UUID()
    let directory: URL
    var spool: URL { directory.appendingPathComponent("spool") }
    var output: URL { directory.appendingPathComponent("stdout") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        try Data().write(to: output)
    }

    func manifest(size: Int, checksum: String) -> Components.Schemas.FrozenExport {
        .init(
            id: export.uuidString,
            studyId: study.uuidString,
            versions: .current,
            capturedAt: .now,
            status: .ready,
            outputCount: 0,
            sha256: checksum,
            byteCount: size,
            codebook: [],
            exclusions: []
        )
    }

    func connectionOptions() throws -> ConnectionOptions {
        let token = directory.appendingPathComponent("token")
        try Data("synthetic-test-credential".utf8).write(to: token)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
        return try ConnectionOptions.parse(["--server", "https://research.example/api/v0", "--token-file", token.path])
    }

    func client(using transport: ExportTransport) throws -> AuthoringClient {
        AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")),
            token: "synthetic-test-credential",
            transport: transport
        )
    }

    func download(using transport: ExportTransport) async throws {
        let output = try FileHandle(forWritingTo: output)
        defer { try? output.close() }
        try await ExportCommand.Download.writeArchive(
            study: study, export: export, using: client(using: transport), temporaryDirectory: spool
        ) { bytes in
            try output.write(contentsOf: bytes)
        }
    }

    func bytes() throws -> Data {
        try Data(contentsOf: output)
    }

    func spoolEntries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: spool.path)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}


struct ExportDownloadTests {
    @Test
    func writesExactBytesOnlyAfterEndOfStreamFromAnUnlinkedSpool() async throws {
        let files = try ExportDownloadFiles()
        let first = Data(repeating: 0xFF, count: 70 * 1024)
        let second = Data([0x00, 0x0D, 0x0A, 0x80])
        let bytes = first + second
        let chunks = ExportChunks([Array(first)[...], Array(second)[...]])
        let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error>(unfolding: {
            let output = try files.bytes()
            let entries = try files.spoolEntries()
            #expect(output.isEmpty)
            #expect(entries.isEmpty)
            return await chunks.next()
        })
        let transport = ExportTransport(
            manifest: files.manifest(size: bytes.count, checksum: checksum(bytes)),
            archive: HTTPBody(stream, length: .unknown, iterationBehavior: .single)
        )
        try await files.download(using: transport)
        #expect(try files.bytes() == bytes)
        #expect(try files.spoolEntries().isEmpty)
        let requests = await transport.requests
        let path = "/studies/\(files.study.uuidString)/exports/\(files.export.uuidString)"
        #expect(requests.map(\.path) == [path, path + "/download"])
        #expect(requests.allSatisfy { $0.headerFields[.authorization] == "Bearer synthetic-test-credential" })
        #expect(requests.last?.headerFields[.acceptEncoding] == "identity")
    }

    @Test(arguments: ["short", "long", "digest", "interrupted", "length", "encoding", "above-old-limit"])
    func rejectsUnverifiedDownloadsWithoutWritingOutput(mode: String) async throws {
        let files = try ExportDownloadFiles()
        let bytes = Data([0x00, 0xFF, 0xAA])
        let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
            continuation.yield(Array(bytes)[...])
            continuation.finish(throwing: mode == "interrupted" ? URLError(.networkConnectionLost) : nil)
        }
        let size = switch mode {
        case "short": 4
        case "long": 2
        case "above-old-limit": 96 * 1024 * 1024 + 1
        default: bytes.count
        }
        let transport = ExportTransport(
            manifest: files.manifest(size: size, checksum: checksum(mode == "digest" ? Data() : bytes)),
            archive: HTTPBody(stream, length: mode == "length" ? .known(4) : .unknown, iterationBehavior: .single),
            encoding: mode == "encoding" ? "gzip" : nil
        )
        await #expect(throws: CLIError.requestFailed) { try await files.download(using: transport) }
        #expect(try files.bytes().isEmpty)
        #expect(try files.spoolEntries().isEmpty)
        // A valid manifest above the former cap reaches the download request.
        #expect(await transport.requests.count == 2)
    }

    @Test(arguments: ["study", "export", "queued", "size", "checksum"])
    func refusesInvalidManifestBeforeRequestingArchive(field: String) async throws {
        let files = try ExportDownloadFiles()
        var manifest = files.manifest(size: 0, checksum: checksum(Data()))
        switch field {
        case "study": manifest.studyId = UUID().uuidString
        case "export": manifest.id = UUID().uuidString
        case "queued": manifest.status = .queued
        case "size": manifest.byteCount = -1
        default: manifest.sha256 = nil
        }
        let transport = ExportTransport(manifest: manifest, archive: HTTPBody(Data()))
        await #expect(throws: CLIError.requestFailed) { try await files.download(using: transport) }
        #expect(await transport.requests.count == 1)
        #expect(try files.bytes().isEmpty)
    }

    @Test(arguments: [
        String(repeating: "a", count: 63),
        String(repeating: "a", count: 65),
        String(repeating: "A", count: 64),
        String(repeating: "a", count: 63) + "g",
        String(repeating: "a", count: 64) + "\n"
    ])
    func refusesMalformedChecksumBeforeRequestingArchive(checksum: String) async throws {
        let files = try ExportDownloadFiles()
        let transport = ExportTransport(manifest: files.manifest(size: 0, checksum: checksum))
        await #expect(throws: CLIError.requestFailed) { try await files.download(using: transport) }
        #expect(await transport.requests.count == 1)
        #expect(try files.bytes().isEmpty)
    }

    @Test(arguments: [302, 403])
    func refusesUnauthorizedArchiveResponse(status: Int) async throws {
        let files = try ExportDownloadFiles()
        let transport = ExportTransport(
            manifest: files.manifest(size: 0, checksum: checksum(Data())), archive: HTTPBody(Data()), status: status
        )
        await #expect(throws: CLIError.httpStatus(status)) { try await files.download(using: transport) }
        #expect(await transport.requests.count == 2)
        #expect(try files.bytes().isEmpty)
    }

    @Test(arguments: [201, 202, 204, 206, 299])
    func rejectsUnexpectedSuccessStatusWithoutReadingProblemBody(status: Int) async throws {
        let files = try ExportDownloadFiles()
        let problem = AsyncThrowingStream<HTTPBody.ByteChunk, any Error>(unfolding: {
            Issue.record("The unexpected status must be rejected before the generated problem decoder reads any bytes")
            throw CancellationError()
        })
        let transport = ExportTransport(
            manifest: files.manifest(size: 0, checksum: checksum(Data())),
            archive: HTTPBody(problem, length: .unknown),
            status: status,
            archiveContentType: "application/problem+json"
        )
        await #expect(throws: CLIError.httpStatus(status)) { try await files.download(using: transport) }
        #expect(await transport.requests.count == 2)
        #expect(try files.bytes().isEmpty)
    }

    @Test(arguments: [true, false])
    func refusesOversizedMetadataBeforeRequestingArchive(knownLength: Bool) async throws {
        let files = try ExportDownloadFiles()
        let manifest = files.manifest(size: 0, checksum: checksum(Data()))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = Array(try encoder.encode(manifest))
        let padding = Array(repeating: UInt8(ascii: " "), count: 64 * 1024)[...]
        let chunks = ExportChunks([json[...]] + Array(repeating: padding, count: 128))
        let stream = AsyncStream<ArraySlice<UInt8>>(unfolding: { await chunks.next() })
        let transport = ExportTransport(
            manifest: manifest,
            archive: HTTPBody(Data()),
            metadataBody: HTTPBody(
                stream, length: knownLength ? .known(Int64(json.count + 128 * padding.count)) : .unknown, iterationBehavior: .single
            )
        )
        await #expect(throws: CLIError.requestFailed) { try await files.download(using: transport) }
        #expect(await transport.requests.count == 1)
        #expect(try files.bytes().isEmpty)
    }

    @Test(arguments: [true, false])
    func preservesCancellationThroughDownloadAndConnection(metadata: Bool) async throws {
        let files = try ExportDownloadFiles()
        let options = try files.connectionOptions()
        let bytes = Data([0x00, 0xFF])
        let cancelled = HTTPBody(AsyncThrowingStream<HTTPBody.ByteChunk, any Error> { continuation in
            continuation.yield([0x00])
            continuation.finish(throwing: CancellationError())
        }, length: .unknown)
        let transport = ExportTransport(
            manifest: files.manifest(size: bytes.count, checksum: checksum(bytes)),
            archive: cancelled,
            metadataBody: metadata ? cancelled : nil
        )
        await #expect(throws: CancellationError.self) {
            try await options.withStreamingClient { _ in
                try await files.download(using: transport)
            }
        }
        #expect(await transport.requests.count == (metadata ? 1 : 2))
        #expect(try files.bytes().isEmpty)
        #expect(try files.spoolEntries().isEmpty)
    }

    @Test
    func cancellationAtEndOfValidArchivePreventsPublishingIt() async throws {
        let files = try ExportDownloadFiles()
        let options = try files.connectionOptions()
        let bytes = Data([0x00, 0xFF])
        let chunks = ExportChunks([Array(bytes)[...]])
        let stream = AsyncStream<HTTPBody.ByteChunk>(unfolding: {
            if let chunk = await chunks.next() {
                return chunk
            }
            withUnsafeCurrentTask { $0?.cancel() }
            return nil
        })
        let transport = ExportTransport(
            manifest: files.manifest(size: bytes.count, checksum: checksum(bytes)),
            archive: HTTPBody(stream, length: .unknown)
        )
        let download = Task {
            try await options.withStreamingClient { _ in
                try await files.download(using: transport)
            }
        }
        await #expect(throws: CancellationError.self) {
            try await download.value
        }
        #expect(await transport.requests.count == 2)
        #expect(try files.bytes().isEmpty)
        #expect(try files.spoolEntries().isEmpty)
    }

    @Test(arguments: [false, true])
    func cancellationDuringPublicationPreservesFullSuccessOrSinkFailure(failSecondWrite: Bool) async throws {
        let files = try ExportDownloadFiles()
        let options = try files.connectionOptions()
        let bytes = Data(repeating: 0xA5, count: 140 * 1024)
        let transport = ExportTransport(
            manifest: files.manifest(size: bytes.count, checksum: checksum(bytes)),
            archive: HTTPBody(bytes)
        )
        let download = Task {
            let output = try FileHandle(forWritingTo: files.output)
            defer { try? output.close() }
            var writes = 0
            try await options.withStreamingClient { _ in
                try await ExportCommand.Download.writeArchive(
                    study: files.study, export: files.export, using: files.client(using: transport), temporaryDirectory: files.spool
                ) { chunk in
                    writes += 1
                    if failSecondWrite, writes == 2 {
                        try output.close()
                    }
                    try output.write(contentsOf: chunk)
                    if writes == 1 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            }
        }
        if failSecondWrite {
            await #expect(throws: CLIError.exportPublicationFailed) { try await download.value }
            #expect(try files.bytes() == bytes.prefix(64 * 1024))
        } else {
            try await download.value
            #expect(try files.bytes() == bytes)
        }
        #expect(await transport.requests.count == 2)
        #expect(try files.spoolEntries().isEmpty)
    }

    private func checksum(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}


extension ExportDownloadTests {
    enum Operation: CaseIterable {
        case create, execute, get, page

        var id: String {
            switch self {
            case .create: Operations.CreateStudyExport.id
            case .execute: Operations.ExecuteStudyExport.id
            case .get: Operations.GetStudyExport.id
            case .page: Operations.GetStudyExportPage.id
            }
        }

        fileprivate func invoke(using client: AuthoringClient, files: ExportDownloadFiles) async throws {
            switch self {
            case .create: _ = try await client.createStudyExport(files.study, requestID: UUID(), versions: .current)
            case .execute:
                let captured = files.manifest(size: 0, checksum: String(repeating: "0", count: 64))
                _ = try await client.prepareStudyExport(files.study, export: files.export, captured: captured, report: { _ in })
            case .get: _ = try await client.getStudyExport(files.study, export: files.export)
            case .page: _ = try await client.getStudyExportPage(files.study, export: files.export, offset: 0, limit: 100)
            }
        }

        func json(manifest: Components.Schemas.FrozenExport) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if self == .page {
                return try encoder.encode(Components.Schemas.FrozenExportPage(exportId: manifest.id, members: []))
            }
            return try encoder.encode(manifest)
        }
    }

    @Test(arguments: Operation.allCases, [201, 202, 204, 206, 299])
    func rejectsUnexpectedMetadataSuccessWithoutReadingBody(operation: Operation, status: Int) async throws {
        let files = try ExportDownloadFiles()
        let stream = AsyncThrowingStream<HTTPBody.ByteChunk, any Error>(unfolding: {
            Issue.record("The unexpected status must be rejected before the metadata body is read")
            throw CancellationError()
        })
        let transport = ExportTransport(
            manifest: files.manifest(size: 0, checksum: String(repeating: "0", count: 64)),
            metadataBody: HTTPBody(stream, length: .unknown),
            metadataOperation: operation.id,
            metadataStatus: status
        )
        await #expect(throws: CLIError.httpStatus(status)) {
            try await operation.invoke(using: files.client(using: transport), files: files)
        }
        #expect(await transport.requests.count == 1)
    }

    @Test(arguments: Operation.allCases)
    func acceptsValidMetadataAndRejectsWrongIdentity(operation: Operation) async throws {
        let files = try ExportDownloadFiles()
        let manifest = files.manifest(size: 0, checksum: String(repeating: "0", count: 64))
        let valid = try operation.json(manifest: manifest)
        let transport = ExportTransport(manifest: manifest, metadataBody: HTTPBody(valid), metadataOperation: operation.id)
        try await operation.invoke(using: files.client(using: transport), files: files)
        #expect(await transport.requests.count == 1)

        var wrong = manifest
        wrong.studyId = UUID().uuidString
        wrong.id = UUID().uuidString
        let invalid = try operation.json(manifest: wrong)
        let invalidTransport = ExportTransport(manifest: manifest, metadataBody: HTTPBody(invalid), metadataOperation: operation.id)
        await #expect(throws: CLIError.requestFailed) {
            try await operation.invoke(using: files.client(using: invalidTransport), files: files)
        }
    }

    @Test(arguments: Operation.allCases)
    func rejectsMalformedMetadata(operation: Operation) async throws {
        let files = try ExportDownloadFiles()
        let transport = ExportTransport(
            manifest: files.manifest(size: 0, checksum: String(repeating: "0", count: 64)),
            metadataBody: HTTPBody(#"{"incomplete":"#),
            metadataOperation: operation.id
        )
        await #expect(throws: CLIError.requestFailed) {
            try await operation.invoke(using: files.client(using: transport), files: files)
        }
        #expect(await transport.requests.count == 1)
    }

    @Test(arguments: Operation.allCases, [true, false])
    func rejectsOversizedMetadataBeforeReadingTheRest(operation: Operation, knownLength: Bool) async throws {
        let files = try ExportDownloadFiles()
        let manifest = files.manifest(size: 0, checksum: String(repeating: "0", count: 64))
        let json = try operation.json(manifest: manifest)
        let padding = Array(repeating: UInt8(ascii: " "), count: 1024 * 1024)[...]
        let paddingCount = operation == .page ? 96 : 8
        let chunks = ExportChunks([Array(json)[...]] + Array(repeating: padding, count: paddingCount))
        let stream = AsyncThrowingStream<HTTPBody.ByteChunk, any Error>(unfolding: {
            if knownLength {
                Issue.record("An oversized Content-Length should be rejected before reading the body")
            }
            // If the client reads past the budget, this escapes as cancellation instead of requestFailed.
            guard let chunk = await chunks.next() else { throw CancellationError() }
            return chunk
        })
        let length: HTTPBody.Length = knownLength ? .known(Int64(json.count + paddingCount * padding.count)) : .unknown
        let transport = ExportTransport(manifest: manifest, metadataBody: HTTPBody(stream, length: length), metadataOperation: operation.id)
        await #expect(throws: CLIError.requestFailed) {
            try await operation.invoke(using: files.client(using: transport), files: files)
        }
        #expect(await transport.requests.count == 1)
    }

    @Test
    func acceptsPageAboveTheJobMetadataBudget() async throws {
        let files = try ExportDownloadFiles()
        let manifest = files.manifest(size: 0, checksum: String(repeating: "0", count: 64))
        let json = try Operation.page.json(manifest: manifest)
        let padding = Array(repeating: UInt8(ascii: " "), count: 1024 * 1024)[...]
        let chunks = ExportChunks([Array(json)[...]] + Array(repeating: padding, count: 9))
        let stream = AsyncStream<HTTPBody.ByteChunk>(unfolding: { await chunks.next() })
        let transport = ExportTransport(manifest: manifest, metadataBody: HTTPBody(stream, length: .unknown), metadataOperation: Operation.page.id)
        try await Operation.page.invoke(using: files.client(using: transport), files: files)
        #expect(await transport.requests.count == 1)
    }
}
