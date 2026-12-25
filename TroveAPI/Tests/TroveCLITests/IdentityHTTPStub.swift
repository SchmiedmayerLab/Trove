//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Synchronization
import Testing


@testable import TroveCLI


/// Records identity-provider requests and answers them from a fixed list.
final class IdentityHTTPStub: IdentityHTTP, @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let url: URL
        let form: [String: String]
    }

    private let state: Mutex<(replies: [(Int, Data)], requests: [Request])>

    private let beforePost: @Sendable () async throws -> Void

    var requests: [Request] {
        state.withLock { $0.requests }
    }

    init(_ replies: [(Int, Data)], beforePost: @escaping @Sendable () async throws -> Void = {}) {
        self.beforePost = beforePost
        state = Mutex((replies, []))
    }

    static func json(_ value: [String: Any], status: Int = 200) throws -> (Int, Data) {
        (status, try JSONSerialization.data(withJSONObject: value))
    }

    static func tokens(access: String = "synthetic-access", refresh: String? = "synthetic-refresh", expiresIn: Int = 300) throws -> (Int, Data) {
        var value: [String: Any] = ["access_token": access, "token_type": "Bearer", "expires_in": expiresIn, "refresh_expires_in": 1800]
        value["refresh_token"] = refresh
        return try json(value)
    }

    static func refreshToken(sessionID: UUID, suffix: String = "fixture") -> String {
        let payload = PKCEAuthorization.base64URL(Data(#"{"sid":"\#(sessionID.uuidString)"}"#.utf8))
        return "header.\(payload).\(suffix)"
    }

    func get(_ url: URL) async throws -> (Int, Data) {
        try reply(.init(method: "GET", url: url, form: [:]))
    }

    func post(_ url: URL, form: [(String, String)]) async throws -> (Int, Data) {
        try await beforePost()
        // Duplicate names would be ambiguous to the identity provider.
        #expect(Set(form.map(\.0)).count == form.count)
        return try reply(.init(method: "POST", url: url, form: Dictionary(uniqueKeysWithValues: form)))
    }

    private func reply(_ request: Request) throws -> (Int, Data) {
        try state.withLock { state in
            state.requests.append(request)
            guard !state.replies.isEmpty else {
                throw CLIError.identityProviderFailed
            }
            return state.replies.removeFirst()
        }
    }
}
