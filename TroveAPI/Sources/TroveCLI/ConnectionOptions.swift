//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import AsyncHTTPClient
import Foundation
import OpenAPIAsyncHTTPClient
import OpenAPIURLSession


#if canImport(FoundationNetworking)
import FoundationNetworking


#endif


struct DraftAccessOptions: ParsableArguments {
    @Option(help: "Grant ID for a registered draft-only client; omit for interactive authority.", transform: CLIInput.uuid) var delegation: UUID?
}


/// Refuse redirects, including same-origin redirects, before another request can carry a credential.
final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}


struct ConnectionOptions: ParsableArguments {
    enum RequestBudget {
        case standard
        case candidateReview
        case hostedCandidateReview
    }

    private static var tokenFileHelp: ArgumentHelp {
        "Owner-only regular file containing the bearer token. Without a token option, the stored `trove login` sign-in is used."
    }

    @Option(help: "API base URL, including its version path, for example https://research.example/api/v0.") var server: String
    @Option(help: ConnectionOptions.tokenFileHelp) var tokenFile: String?
    @Flag(help: "Read the bearer token from piped standard input; interactive terminals are refused.") var tokenStdin = false
    @Flag(help: "Allow HTTP only for a numeric loopback address during local development.") var allowInsecureLoopback = false

    static func endpoint(_ value: String, allowInsecureLoopback: Bool) throws -> URL {
        guard let components = URLComponents(string: value),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else {
            throw CLIError.invalidEndpoint
        }
        let secure = components.scheme?.lowercased() == "https"
        let loopback = ["127.0.0.1", "::1", "[::1]"].contains(host)
        guard secure || (allowInsecureLoopback && components.scheme == "http" && loopback) else {
            throw CLIError.invalidEndpoint
        }
        return url
    }

    static func sessionConfiguration(for budget: RequestBudget = .standard) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        if budget != .standard {
            // One questionnaire and up to eight sequential pair validations at 130 seconds each,
            // plus 30 seconds for scenario evaluation, database work and transport.
            // A registered hosted route can spend at most another 120 seconds on the proposal.
            let hostedTimeout: TimeInterval = budget == .hostedCandidateReview ? 120 : 0
            let reviewTimeout: TimeInterval = (1 + 8) * 130 + 30 + hostedTimeout
            configuration.timeoutIntervalForRequest = reviewTimeout
            configuration.timeoutIntervalForResource = reviewTimeout
        }
        return configuration
    }

    /// An explicit token option wins. Otherwise the stored sign-in of the client the command needs is used:
    /// the draft-editor client with `--delegation`, the interactive client without it.
    func bearerToken(endpoint: URL, delegated: Bool) async throws -> String {
        try await tokenProvider(endpoint: endpoint, delegated: delegated)()
    }

    private func tokenProvider(endpoint: URL, delegated: Bool) throws -> @Sendable () async throws -> String {
        if tokenFile != nil || tokenStdin {
            let token = try CredentialInput.read(file: tokenFile, standardInput: tokenStdin)
            return { token }
        }
        guard let store = PlatformCredentialStore.current else {
            throw CLIError.invalidCredential
        }
        let key = SessionKey(server: endpoint, client: delegated ? .draftEditor : .interactive)
        let credentials = SessionCredentials(store: store, http: URLSessionIdentityHTTP())
        return { try await credentials.accessToken(for: key) }
    }

    /// Keep the streaming transport alive until the complete response has been consumed.
    func withStreamingClient(_ operation: (AuthoringClient) async throws -> Void) async throws {
        let endpoint = try Self.endpoint(server, allowInsecureLoopback: allowInsecureLoopback)
        // Piped credentials are read once. Stored access tokens can refresh between polls.
        let credentials = try tokenProvider(endpoint: endpoint, delegated: false)
        let http = HTTPClient(configuration: .init(
            redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(30), read: .seconds(60))
        ))
        do {
            let client = AuthoringClient(
                serverURL: endpoint,
                tokenProvider: credentials,
                transport: AsyncHTTPClientTransport(configuration: .init(client: http, timeout: .minutes(10)))
            )
            try await operation(client)
        } catch {
            try? await http.shutdown()
            throw CLIError.preservingCancellation(error)
        }
        // The output is already complete; a shutdown failure must not suggest downloading again.
        try? await http.shutdown()
    }

    func client(delegated: Bool = false, budget: RequestBudget = .standard) async throws -> AuthoringClient {
        let endpoint = try Self.endpoint(server, allowInsecureLoopback: allowInsecureLoopback)
        let token = try await bearerToken(endpoint: endpoint, delegated: delegated)
        let configuration = Self.sessionConfiguration(for: budget)
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        return AuthoringClient(
            serverURL: endpoint,
            token: token,
            transport: URLSessionTransport(configuration: .init(session: session))
        )
    }
}
