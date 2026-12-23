//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import VaporTesting


/// A request shared by a configured authorization fixture and the route inventory.
struct AuthRouteRequest: Sendable {
    let method: HTTPMethod
    let path: String
    let body: (any Encodable & Sendable)?
    let ifMatch: String?
    let idempotencyKey: UUID?

    var normalizedRoute: String {
        let segments = path.split(separator: "?", maxSplits: 1).first?.split(separator: "/") ?? []
        let normalized = segments.map { UUID(uuidString: String($0)) == nil ? String($0) : "*" }.joined(separator: "/")
        return "\(method.rawValue) /\(normalized)"
    }

    init(
        _ method: HTTPMethod,
        _ path: String,
        body: (any Encodable & Sendable)? = nil,
        ifMatch: UUID? = nil,
        idempotencyKey: UUID? = nil,
        stateTag: String? = nil
    ) {
        self.method = method
        self.path = path
        self.body = body
        self.ifMatch = stateTag ?? ifMatch.map { "\"\($0.uuidString)\"" }
        self.idempotencyKey = idempotencyKey
    }

    func send(on app: Application, token: String?) async throws -> TestingHTTPResponse {
        try await app.sendRequest(method, path) { request in
            request.bearerAuth(token)
            if let ifMatch {
                request.headers.replaceOrAdd(name: "If-Match", value: ifMatch)
            }
            if let idempotencyKey {
                request.headers.replaceOrAdd(name: "Idempotency-Key", value: idempotencyKey.uuidString)
            }
            if let body {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                request.headers.contentType = .json
                request.body = .init(data: try encoder.encode(body))
            }
        }
    }

    func expectStatus(_ status: HTTPStatus, on app: Application, token: String?, noStore: Bool = false) async throws {
        let response = try await send(on: app, token: token)
        #expect(response.status == status, "Expected \(status.code) for \(method.rawValue) \(path), got \(response.status.code)")
        if noStore {
            #expect(response.headers.first(name: "Cache-Control") == "no-store")
        }
    }
}
