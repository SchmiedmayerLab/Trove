// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import HTTPTypes
import OpenAPIRuntime
import Synchronization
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
            let length = Mutex<Int?>(nil)
            _ = try await middleware.intercept(request, body: body, metadata: .init(), operationID: operationID) { _, body, _ in
                if let body {
                    let count = try await BoundedRequestBody.collect(body, upTo: .max).count
                    length.withLock { $0 = count }
                }
                return (.init(status: .ok), nil)
            }
            return length.withLock { $0 }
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

    @Test
    func consentSubmissionsStreamWithinTheirTotalLimit() async throws {
        let limit = RequestBodyLimitMiddleware.consentBytes
        let operation = Operations.PostParticipantEnrollmentsEnrollmentIdConsents.id
        for declared in [true, false] {
            let largest = try await Self.received(
                RequestBodyLimitMiddleware(), body: Self.body(bytes: limit, declared: declared), operationID: operation
            )
            #expect(largest == limit)
        }
        do {
            _ = try await Self.received(
                RequestBodyLimitMiddleware(), body: Self.body(bytes: limit + 1, declared: true), operationID: operation
            )
            Issue.record("An oversized consent submission reached its handler")
        } catch let error as TroveServer.ServerError {
            #expect(error.status == .contentTooLarge)
        }
        do {
            _ = try await Self.received(
                RequestBodyLimitMiddleware(), body: Self.body(bytes: limit + 1, declared: false), operationID: operation
            )
            Issue.record("An oversized consent submission was read completely")
        } catch let error as BoundedRequestBody.ReadError {
            #expect(error == .tooLarge)
        }
    }

    @Test
    func failedReadIsAnInvalidRequest() async throws {
        struct ConnectionLost: Error {}
        let stream = AsyncThrowingStream<HTTPBody.ByteChunk, any Error> { $0.finish(throwing: ConnectionLost()) }
        do {
            _ = try await Self.received(
                RequestBodyLimitMiddleware(),
                body: HTTPBody(stream, length: .unknown, iterationBehavior: .single),
                operationID: Operations.ObserveAccountAttribute.id
            )
            Issue.record("An interrupted body reached its handler")
        } catch let error as TroveServer.ServerError {
            #expect(error.status == .badRequest)
        }
    }
}
