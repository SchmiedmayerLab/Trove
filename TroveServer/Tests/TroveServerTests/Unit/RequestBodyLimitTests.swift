// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import HTTPTypes
import OpenAPIRuntime
import Testing
import TroveAPIServer
@testable import TroveServer


struct RequestBodyLimitTests {
    private static let request = HTTPRequest(method: .post, scheme: "https", authority: "example.test", path: "/")

    /// The body as the transport passes it on: single use, with the length the client declared.
    private static func body(bytes: Int, declared: Bool) -> HTTPBody {
        let stream = AsyncStream<HTTPBody.ByteChunk> { continuation in
            continuation.yield(ArraySlice(repeating: 0x20, count: bytes))
            continuation.finish()
        }
        return HTTPBody(stream, length: declared ? .known(Int64(bytes)) : .unknown, iterationBehavior: .single)
    }

    private static func received(_ middleware: any ServerMiddleware, body: HTTPBody, operationID: String) async throws -> Int? {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            var length: Int?
            _ = try await middleware.intercept(request, body: body, metadata: .init(), operationID: operationID) { _, body, _ in
                if let body { length = try await BoundedRequestBody.collect(body, upTo: .max).count }
                return (.init(status: .ok), nil)
            }
            return length
        }
    }

    @Test(arguments: [true, false])
    func omissionSubmissionsAreBoundedBeforeDecoding(declared: Bool) async throws {
        let limit = ClinicalRequestBodyMiddleware.omissionBytes
        let operation = Operations.SubmitParticipantOmissions.id
        let largest = try await Self.received(
            ClinicalRequestBodyMiddleware(), body: Self.body(bytes: limit, declared: declared), operationID: operation
        )
        #expect(largest == limit)
        let error = await #expect(throws: TroveServer.ServerError.self) {
            try await Self.received(
                ClinicalRequestBodyMiddleware(), body: Self.body(bytes: limit + 1, declared: declared), operationID: operation
            )
        }
        #expect(error?.status == .contentTooLarge)
    }

    @Test(arguments: [true, false])
    func jsonBodiesWithoutTheirOwnLimitAreBounded(declared: Bool) async throws {
        let limit = RequestBodyLimitMiddleware.limit
        let operation = Operations.ObserveAccountAttribute.id
        let largest = try await Self.received(
            RequestBodyLimitMiddleware(), body: Self.body(bytes: limit, declared: declared), operationID: operation
        )
        #expect(largest == limit)
        let error = await #expect(throws: TroveServer.ServerError.self) {
            try await Self.received(
                RequestBodyLimitMiddleware(), body: Self.body(bytes: limit + 1, declared: declared), operationID: operation
            )
        }
        #expect(error?.status == .contentTooLarge)
    }

    @Test
    func boundedAndStreamedBodiesPassUnchanged() async throws {
        let bytes = RequestBodyLimitMiddleware.limit + 1
        let bounded = try await Self.received(
            RequestBodyLimitMiddleware(),
            body: HTTPBody([UInt8](repeating: 0x20, count: bytes)),
            operationID: Operations.SubmitParticipantEventBatch.id
        )
        #expect(bounded == bytes)
        let streamed = try await Self.received(
            RequestBodyLimitMiddleware(),
            body: Self.body(bytes: bytes, declared: true),
            operationID: Operations.UploadParticipantRecordingTransfer.id
        )
        #expect(streamed == bytes)
    }
}
