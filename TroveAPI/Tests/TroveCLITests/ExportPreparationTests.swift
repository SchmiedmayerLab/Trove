// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
import TroveAPIClient
@testable import TroveCLI


private actor PreparationTransport: ClientTransport {
    private let busy: Set<Int>
    private var replies: ArraySlice<Components.Schemas.FrozenExport>
    private(set) var operations: [String] = []
    private(set) var authorization: [String?] = []

    /// Requests at the `busy` positions are refused with 503 and take no reply.
    init(_ replies: [Components.Schemas.FrozenExport], busy: Set<Int> = []) {
        self.busy = busy
        self.replies = replies[...]
    }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        operations.append(operationID)
        authorization.append(request.headerFields[.authorization])
        if busy.contains(operations.count - 1) {
            return (.init(status: .serviceUnavailable), nil)
        }
        let reply = replies.popFirst()
        let manifest = try #require(reply)
        let path = "/studies/\(manifest.studyId)/exports"
        switch operationID {
        case Operations.CreateStudyExport.id:
            #expect(request.method == .post)
            #expect(request.path == path)
        case Operations.ExecuteStudyExport.id:
            #expect(request.method == .post)
            #expect(request.path == path + "/\(manifest.id)/execution?background=true")
        case Operations.GetStudyExport.id:
            #expect(request.method == .get)
            #expect(request.path == path + "/\(manifest.id)")
        default:
            Issue.record("Unexpected export operation")
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
        return (.init(status: .ok, headerFields: headers), HTTPBody(try encoder.encode(manifest)))
    }
}


struct ExportPreparationTests {
    private typealias Manifest = Components.Schemas.FrozenExport

    private actor Tokens {
        var count = 0

        func next() -> String {
            count += 1
            return "synthetic-\(count)"
        }
    }

    private static func receipt() -> Manifest {
        .init(
            id: UUID().uuidString,
            studyId: UUID().uuidString,
            versions: .history,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scope: .init(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: true, subjectIds: []),
            status: .queued,
            preparation: .awaiting,
            outputCount: 0,
            codebook: [],
            exclusions: []
        )
    }

    private static func session(_ transport: PreparationTransport) throws -> AuthoringClient {
        AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
    }

    @Test
    func submitsOnceAndReportsOnlyChangesBeforeReadiness() async throws {
        let receipt = Self.receipt()
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        var queued = receipt
        queued.preparation = .queued
        var preparing = receipt
        preparing.preparation = .preparing
        var ready = receipt
        ready.preparation = nil
        ready.status = .ready
        let transport = PreparationTransport([queued, queued, preparing, ready])
        var waits = 0
        var states: [Components.Schemas.FrozenExportPreparation] = []
        let tokens = Tokens()
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")),
            tokenProvider: { await tokens.next() },
            transport: transport
        )
        let result = try await client.prepareStudyExport(
            study,
            export: export,
            captured: receipt,
            maximumReads: 3,
            wait: { waits += 1 },
            report: { states.append($0) }
        )
        #expect(result == ready)
        #expect(waits == 3)
        #expect(states == [.queued, .preparing])
        #expect(await transport.operations == [Operations.ExecuteStudyExport.id] + Array(repeating: Operations.GetStudyExport.id, count: 3))
        #expect(await transport.authorization == (1...4).map { "Bearer synthetic-\($0)" })
    }

    @Test(arguments: [true, false])
    func stopsOnBlocked(initially: Bool) async throws {
        let receipt = Self.receipt()
        var queued = receipt
        queued.preparation = .queued
        var blocked = receipt
        blocked.preparation = .blocked
        let transport = PreparationTransport(initially ? [blocked] : [queued, blocked])
        let session = try Self.session(transport)
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        var waits = 0
        await #expect(throws: CLIError.exportPreparationFailed(export, .exportPreparationBlocked)) {
            try await session.prepareStudyExport(
                study, export: export, captured: receipt, maximumReads: 3, wait: { waits += 1 }, report: { _ in }
            )
        }
        #expect(waits == (initially ? 0 : 1))
        #expect(await transport.operations.count == (initially ? 1 : 2))
        #expect(CLIError.exportPreparationBlocked.description.contains("original requester"))
    }

    @Test
    func stopsAfterTheAllowedReadsAndNamesTheExport() async throws {
        let receipt = Self.receipt()
        var preparing = receipt
        preparing.preparation = .preparing
        let transport = PreparationTransport([preparing, preparing, preparing])
        let session = try Self.session(transport)
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        var waits = 0
        await #expect(throws: CLIError.exportPreparationFailed(export, .exportPreparationPending)) {
            try await session.prepareStudyExport(
                study, export: export, captured: receipt, maximumReads: 2, wait: { waits += 1 }, report: { _ in }
            )
        }
        #expect(waits == 2)
        #expect(await transport.operations.count == 3)
    }

    @Test
    func repeatsBusyReadsWithinTheAllowedNumber() async throws {
        let receipt = Self.receipt()
        var preparing = receipt
        preparing.preparation = .preparing
        var ready = receipt
        ready.preparation = nil
        ready.status = .ready
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        let session = try Self.session(PreparationTransport([preparing, ready], busy: [1, 2]))
        let result = try await session.prepareStudyExport(
            study, export: export, captured: receipt, maximumReads: 3, wait: {}, report: { _ in }
        )
        #expect(result == ready)

        let transport = PreparationTransport([preparing], busy: [1, 2])
        let refused = try Self.session(transport)
        await #expect(throws: CLIError.exportPreparationFailed(export, .exportPreparationPending)) {
            try await refused.prepareStudyExport(
                study, export: export, captured: receipt, maximumReads: 2, wait: {}, report: { _ in }
            )
        }
        #expect(await transport.operations.count == 3)
    }

    @Test
    func rejectedReadNamesTheExport() async throws {
        let receipt = Self.receipt()
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        let session = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")),
            token: "synthetic",
            transport: try AuthoringTransport(response: ["title": "Unauthorized"], status: 401)
        )
        await #expect(throws: CLIError.exportPreparationFailed(export, .httpStatus(401))) {
            try await session.prepareStudyExport(study, export: export, captured: receipt, maximumReads: 1, wait: {}, report: { _ in })
        }
        let pipe = Pipe()
        let exit = CLIEntryPoint.writeHTTPFailure(401, hostedRecovery: nil, export: export, to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        let written = try #require(try pipe.fileHandleForReading.readToEnd())
        let document = try #require(JSONSerialization.jsonObject(with: written) as? [String: [String: Any]])
        #expect(exit == 10)
        #expect(document["error"]?["exportId"] as? String == export.uuidString)
    }

    @Test(arguments: ["0", "1441"])
    func waitingTimeIsBounded(minutes: String) {
        #expect(throws: (any Error).self) {
            try TroveCommand.parseAsRoot([
                "export", "execute", UUID().uuidString, "--study", UUID().uuidString, "--server", "https://research.example",
                "--wait-minutes", minutes
            ])
        }
    }

    @Test
    func cancellingTheWaitDoesNotReadAgain() async throws {
        let receipt = Self.receipt()
        var queued = receipt
        queued.preparation = .queued
        let transport = PreparationTransport([queued])
        let session = try Self.session(transport)
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        await #expect(throws: CancellationError.self) {
            try await session.prepareStudyExport(
                study, export: export, captured: receipt, maximumReads: 3, wait: { throw CancellationError() }, report: { _ in }
            )
        }
        #expect(await transport.operations == [Operations.ExecuteStudyExport.id])
    }

    @Test(arguments: ["version", "scope"])
    func rejectsMismatchingPoll(field: String) async throws {
        let receipt = Self.receipt()
        var queued = receipt
        queued.preparation = .queued
        var changed = receipt
        changed.status = .ready
        changed.preparation = nil
        if field == "version" {
            changed.versions = .current
        } else {
            changed.scope?.subjectIds = nil
        }
        let transport = PreparationTransport([queued, changed])
        let session = try Self.session(transport)
        let study = try CLIInput.uuid(receipt.studyId)
        let export = try CLIInput.uuid(receipt.id)
        await #expect(throws: CLIError.exportPreparationFailed(export, .requestFailed)) {
            try await session.prepareStudyExport(study, export: export, captured: receipt, maximumReads: 3, wait: {}, report: { _ in })
        }
        #expect(await transport.operations.count == 2)
    }
}


extension AuthoringClient {
    /// Prepares the export and throws the failure without the export it names.
    func executeStudyExport(_ study: UUID, export: UUID, captured: Components.Schemas.FrozenExport) async throws {
        do {
            _ = try await prepareStudyExport(study, export: export, captured: captured, maximumReads: 1, report: { _ in })
        } catch let CLIError.exportPreparationFailed(id, failure) where id == export {
            throw failure
        }
    }
}
