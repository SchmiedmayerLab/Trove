// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization
import Testing
@testable import TroveServer


struct HostedAuthoringDispatchGateTests {
    private actor Recorder {
        private(set) var sendCount = 0

        nonisolated func transport(
            _ gate: HostedAuthoringDispatchGate
        ) -> @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?) {
            { request, body, url in
                try await gate.forward {}
                return try await self.send(request, body, url)
            }
        }

        func send(_ request: HTTPRequest, _ body: HTTPBody?, _ url: URL) async throws -> (HTTPResponse, HTTPBody?) {
            sendCount += 1
            let body = try #require(body)
            let bytes = try await BoundedRequestBody.collect(body, upTo: 16)
            #expect(bytes == Data("fixture".utf8))
            #expect(request.method == .post && url.host == "provider.example")
            return (.init(status: .ok), nil)
        }
    }

    private static let request = HTTPRequest(method: .post, scheme: "https", authority: "provider.example", path: "/responses")

    @Test
    func oneReviewedOperationCanForwardOnce() async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let recorder = Recorder()
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint, operation: .responses, maximumBodyBytes: 16, deadline: .now + .seconds(5), authorize: { try await $0() }
        )
        let (first, _) = try await gate.intercept(
            Self.request, body: HTTPBody(Data("fixture".utf8)), baseURL: endpoint, operationID: "createResponse", next: recorder.transport(gate)
        )
        #expect(first.status == .ok)
        await #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) {
            _ = try await gate.intercept(
                Self.request, body: HTTPBody(Data("fixture".utf8)), baseURL: endpoint, operationID: "createResponse", next: recorder.transport(gate)
            )
        }
        #expect(await gate.close() == .possiblySent)
        #expect(await recorder.sendCount == 1)
    }

    @Test
    func transportStartsWithinAuthorization() async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let held = Mutex(false)
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint, operation: .responses, maximumBodyBytes: 16, deadline: .now + .seconds(5)
        ) { handoff in
            held.withLock { $0 = true }
            defer { held.withLock { $0 = false } }
            try await handoff()
        }
        _ = try await gate.intercept(
            Self.request, body: HTTPBody(Data("fixture".utf8)), baseURL: endpoint, operationID: "createResponse"
        ) { _, _, _ in
            try await gate.forward {
                #expect(held.withLock { $0 })
            }
            #expect(!held.withLock { $0 })
            return (.init(status: .ok), nil)
        }
        #expect(await gate.close() == .possiblySent)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingWhileDetachedAuthorizationWaitsPreventsHandoff() async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let launches = Mutex(0)
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint, operation: .responses, maximumBodyBytes: 16, deadline: .now + .seconds(5)
        ) { handoff in
            try await Task.detached {
                entered.continuation.yield(())
                entered.continuation.finish()
                for await _ in release.stream {}
                try await handoff()
            }.value
        }
        let caller = Task {
            try await gate.intercept(
                Self.request, body: HTTPBody(Data("fixture".utf8)), baseURL: endpoint, operationID: "createResponse"
            ) { _, _, _ in
                try await gate.forward { launches.withLock { $0 += 1 } }
                return (.init(status: .ok), nil)
            }
        }
        var signal = entered.stream.makeAsyncIterator()
        _ = await signal.next()
        caller.cancel()
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(await gate.close() == .notForwarded)
        #expect(launches.withLock { $0 } == 0)
    }

    @Test(arguments: [
        (#"{"store":true}"#, 256),
        (#"{"input":"fixed"}"#, 256),
        (#"{"store":null}"#, 256),
        (#"{"store":0}"#, 256),
        (#"{"store":false,"store":true}"#, 256),
        (#"{"store":true,"store":false}"#, 256),
        (#"{"store":false,"st\u006fre":true}"#, 256),
        (#"{"st\u006fre":true,"store":false}"#, 256),
        (#"{"store":false,"storeResponses":true}"#, 256),
        (#"{"storeResponses":true,"store":false}"#, 256),
        (#"{"store":false,"store_responses":true}"#, 256),
        (#"{"store_responses":true,"store":false}"#, 256),
        (#"{"store":false,"store_\u0072esponses":true}"#, 256),
        (#"{"store_\u0072esponses":true,"store":false}"#, 256),
        (#"{"store":false,"max_output_tokens":8,"maxOutputTokens":9}"#, 256),
        (#"{"store":false,"maxOutputTokens":9,"max_output_tokens":8}"#, 256),
        (#"{"store":false,"max_output_tokens":8,"max\u004futputTokens":9}"#, 256),
        (#"{"store":false,"max\u004futputTokens":9,"max_output_tokens":8}"#, 256),
        (#"{"store":false,"reasoning":{"summary":"auto","Summary":"auto"}}"#, 256),
        (#"{"store":false,"reasoning":{"Summary":"auto","summary":"auto"}}"#, 256),
        (#"{"store":false,"text":{"format":{"type":"text","Type":"text"}}}"#, 256),
        (#"{"store":false,"stream":{"flag":true}}"#, 256),
        (#"{"store":false}"#, 8)
    ])
    func invalidCheckStorageNeverCallsTransport(_ body: String, _ limit: Int) async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let destination = HostedAuthoringRoute.GroveEndpoint(url: endpoint, model: "fixture-model")
        let gate = destination.checkDispatchGate(maximumWireBytes: limit, authorize: { try await $0() })
        let recorder = Recorder()
        await #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) {
            _ = try await gate.intercept(
                Self.request, body: HTTPBody(Data(body.utf8)), baseURL: endpoint, operationID: "createResponse", next: recorder.transport(gate)
            )
        }
        #expect(await gate.close() == .notForwarded)
        #expect(await recorder.sendCount == 0)
    }

    @Test
    func checkForwardsExplicitDisabledStorageWithoutRewriting() async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let destination = HostedAuthoringRoute.GroveEndpoint(url: endpoint, model: "fixture-model")
        let bytes = Data("""
            {"store":false,"stream":true,"model":"fixture-model","max_output_tokens":8,
             "reasoning":{"summary":"auto"},
             "input":[{"role":"user","content":"Reply with exactly OK."}]}
            """.utf8)
        let gate = destination.checkDispatchGate(maximumWireBytes: bytes.count, authorize: { try await $0() })
        let (response, _) = try await gate.intercept(
            Self.request, body: HTTPBody(bytes), baseURL: endpoint, operationID: "createResponse"
        ) { _, body, url in
            try await gate.forward {}
            #expect(url == endpoint)
            let body = try #require(body)
            #expect(try await BoundedRequestBody.collect(body, upTo: bytes.count) == bytes)
            return (.init(status: .ok), nil)
        }
        #expect(response.status == .ok)
        #expect(await gate.close() == .possiblySent)
    }

    @Test(arguments: [
        (#""store":false"#, #""storeResponses":true"#),
        (#""max_output_tokens":8"#, #""maxOutputTokens":9"#),
        (#""max_output_tokens":8"#, #""max\u004futputTokens":9"#),
        (#""previous_response_id":null"#, #""previousResponseId":"other""#),
        (#""file_data":"data:application/pdf;base64,Zml4dHVyZQ==""#, #""fileData":"unexpected""#),
        (#""file_data":"data:application/pdf;base64,Zml4dHVyZQ==""#, #""file\u0044ata":"unexpected""#),
        (#""file_id":null"#, #""fileId":"other""#),
        (#""file_url":null"#, #""fileUrl":"https://other.example/other.pdf""#),
        (#""filename":"source.pdf""#, #""file_name":"other.pdf""#),
        (#""summary":"auto""#, #""Summary":"auto""#)
    ])
    func hostedAliasesNeverCallAuthorityOrTransport(_ canonical: String, _ alias: String) async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let document = HostedAuthoringInference.Document(bytes: Data("fixture".utf8), format: .pdf)
        let bytes = """
            {"model":"fixture-model","store":false,"stream":true,"max_output_tokens":8,"previous_response_id":null,
             "reasoning":{"summary":"auto"},"input":[{"role":"user","content":"synthetic passage"},
             {"type":"message","role":"user","content":[{"type":"input_file","filename":"\(document.filename)",
             "file_data":"data:application/pdf;base64,Zml4dHVyZQ==","file_id":null,"file_url":null}]}]}
            """
        let validate: @Sendable (Data) throws -> Void = {
            try HostedAuthoringWireRequest.validate($0, model: "fixture-model", outputTokens: 8, document: document)
        }
        try validate(Data(bytes.utf8))
        #expect(bytes.contains(canonical))
        for members in [canonical + "," + alias, alias + "," + canonical] {
            let ambiguous = bytes.replacingOccurrences(of: canonical, with: members)
            let gate = HostedAuthoringDispatchGate(
                endpoint: endpoint, operation: .responses, maximumBodyBytes: 1024, deadline: .now + .seconds(5), validateBody: validate
            ) { _ in
                Issue.record("Ambiguous hosted request reached final authorization")
            }
            let recorder = Recorder()
            await #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) {
                _ = try await gate.intercept(
                    Self.request,
                    body: HTTPBody(Data(ambiguous.utf8)),
                    baseURL: endpoint,
                    operationID: "createResponse",
                    next: recorder.transport(gate)
                )
            }
            #expect(await gate.close() == .notForwarded)
            #expect(await recorder.sendCount == 0)
        }
    }

    @Test(arguments: ["wrong-operation", "wrong-path", "wrong-endpoint", "oversize", "expired", "revoked", "closed"])
    func refusedRequestNeverCallsTransport(_ scenario: String) async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let other = try #require(URL(string: "https://other.example/v1"))
        let recorder = Recorder()
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint,
            operation: .responses,
            maximumBodyBytes: scenario == "oversize" ? 2 : 16,
            deadline: scenario == "expired" ? .now - .seconds(1) : .now + .seconds(5),
            authorize: { handoff in
                if scenario == "revoked" { throw HostedAuthoringDispatchGate.Refusal.unavailable }
                try await handoff()
            }
        )
        if scenario == "closed" {
            #expect(await gate.close() == .notForwarded)
        }
        var request = Self.request
        if scenario == "wrong-path" {
            request.path = "/models"
        }
        await #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) {
            _ = try await gate.intercept(
                request,
                body: HTTPBody(Data("fixture".utf8)),
                baseURL: scenario == "wrong-endpoint" ? other : endpoint,
                operationID: scenario == "wrong-operation" ? "retrieveModel" : "createResponse",
                next: recorder.transport(gate)
            )
        }
        #expect(await gate.close() == .notForwarded)
        #expect(await recorder.sendCount == 0)
    }
}


extension HostedAuthoringDispatchGateTests {
    private static func expectMalformedContent(text: String = #"{"type":"input_text","text":"passage"}"#, fileMember: String = "") async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let document = HostedAuthoringInference.Document(bytes: Data([0x28]), format: .pdf)
        func body(_ text: String, _ fileMember: String) -> Data {
            Data("""
                {"model":"fixture","max_output_tokens":8,"store":false,"input":[{"content":[\(text),
                {"type":"input_file","filename":"source.pdf","file_data":"data:application/pdf;base64,KA=="\(fileMember)}]}]}
                """.utf8)
        }
        let validate: @Sendable (Data) throws -> Void = {
            try HostedAuthoringWireRequest.validate($0, model: "fixture", outputTokens: 8, document: document)
        }
        try validate(body(#"{"type":"input_text","text":"passage"}"#, ""))
        let mixed = body(text, fileMember)
        let gate = HostedAuthoringDispatchGate(
            endpoint: endpoint, operation: .responses, maximumBodyBytes: 1024, deadline: .now + .seconds(5), validateBody: validate
        ) { handoff in
            Issue.record("Malformed content reached final authorization")
            try await handoff()
        }
        let recorder = Recorder()
        await #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) {
            _ = try await gate.intercept(
                Self.request, body: HTTPBody(mixed), baseURL: endpoint, operationID: "createResponse", next: recorder.transport(gate)
            )
        }
        #expect(await gate.close() == .notForwarded)
        #expect(await recorder.sendCount == 0)
    }

    @Test(arguments: ["file_data", "file_id", "file_url", "filename"], ["null", #""unexpected""#])
    func hostedTextRejectsFileFieldsBeforeHandoff(field: String, value: String) async throws {
        let text = #"{"type":"input_text","text":"passage","\#(field)":\#(value)}"#
        try await Self.expectMalformedContent(text: text)
    }

    @Test(arguments: [#"{"type":"input_text"}"#, #"{"type":"input_text","text":null}"#, #"{"type":"input_text","text":42}"#])
    func hostedTextRequiresAString(text: String) async throws {
        try await Self.expectMalformedContent(text: text)
    }

    @Test(arguments: ["null", #""passage""#])
    func hostedFileRejectsTextPresence(value: String) async throws {
        try await Self.expectMalformedContent(fileMember: #","text":\#(value)"#)
    }

    @Test
    func hostedFileDataRequiresExactBase64Bytes() throws {
        let document = HostedAuthoringInference.Document(bytes: Data([0x28]), format: .pdf)
        let expected = "data:application/pdf;base64," + document.bytes.base64EncodedString()
        let alias = "data:application/pdf;base64,\u{212A}A=="
        #expect(expected == alias)
        #expect(!expected.utf8.elementsEqual(alias.utf8))

        func validate(_ dataURL: String) throws {
            let body = """
                {"model":"fixture","max_output_tokens":8,"store":false,"input":[{"content":[
                {"type":"input_file","filename":"source.pdf","file_data":"\(dataURL)"}]}]}
                """
            try HostedAuthoringWireRequest.validate(Data(body.utf8), model: "fixture", outputTokens: 8, document: document)
        }
        try validate(expected)
        #expect(throws: HostedAuthoringDispatchGate.Refusal.unavailable) { try validate(alias) }
    }
}
