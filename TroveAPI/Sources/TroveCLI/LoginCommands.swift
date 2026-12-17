//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation


#if canImport(Darwin)
import Darwin


#elseif canImport(Glibc)
import Glibc


#endif


struct Logout: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logout",
        abstract: "End a stored sign-in at the identity provider and remove it from the Keychain.",
        discussion: """
            The local sign-in is removed even when the identity provider cannot be reached. In that case the command \
            exits 1 after printing its summary, and the refresh token stays valid at the identity provider until it expires.
            """
    )
    @OptionGroup var session: SessionOptions

    mutating func run() async throws {
        let store = try SessionOptions.store()
        let key = try session.key()
        let credentials = SessionCredentials(store: store, http: URLSessionIdentityHTTP())
        guard let (stored, revoked) = try await credentials.logout(key) else {
            try CLIInput.write(SessionSummary(
                server: key.server,
                clientId: key.client.rawValue,
                issuer: nil,
                accessTokenExpiresAt: nil,
                refreshTokenExpiresAt: nil,
                removed: false,
                revoked: nil
            ))
            return
        }
        try CLIInput.write(SessionSummary(
            server: key.server,
            clientId: key.client.rawValue,
            issuer: stored?.provider.issuer.absoluteString,
            accessTokenExpiresAt: nil,
            refreshTokenExpiresAt: nil,
            removed: true,
            revoked: revoked
        ))
        if !revoked {
            throw CLIError.revocationFailed
        }
    }
}


/// Selects one stored sign-in: the API server its tokens belong to and the OAuth client.
struct SessionOptions: ParsableArguments {
    @Option(help: "API base URL, including its version path. Stored tokens are sent only to this exact URL.") var server: String
    @Flag(help: "Use the delegated draft-editor client, whose tokens work only with `--delegation`.") var draftEditor = false
    @Flag(help: "Allow HTTP only for a loopback address during local development.") var allowInsecureLoopback = false

    var client: LoginClient {
        draftEditor ? .draftEditor : .interactive
    }

    static func store() throws -> any CredentialStore {
        guard let store = PlatformCredentialStore.current else {
            throw CLIError.loginUnsupported
        }
        return store
    }

    func key() throws -> SessionKey {
        try SessionKey(server: ConnectionOptions.endpoint(server, allowInsecureLoopback: allowInsecureLoopback), client: client)
    }
}


/// The result of a login or logout; it never contains a token.
struct SessionSummary: Encodable {
    let server: String
    let clientId: String
    let issuer: String?
    let accessTokenExpiresAt: Date?
    let refreshTokenExpiresAt: Date?
    // Login omits logout fields; logout distinguishes no stored session from failed revocation.
    let removed: Bool? // swiftlint:disable:this discouraged_optional_boolean
    let revoked: Bool? // swiftlint:disable:this discouraged_optional_boolean
    var previousRevocation: PreviousRevocation?

    static func login(_ stored: StoredSession, for key: SessionKey, previousRevocation: PreviousRevocation?) -> Self {
        Self(
            server: key.server,
            clientId: stored.client,
            issuer: stored.provider.issuer.absoluteString,
            accessTokenExpiresAt: stored.accessTokenExpiresAt,
            refreshTokenExpiresAt: stored.refreshTokenExpiresAt,
            removed: nil,
            revoked: nil,
            previousRevocation: previousRevocation
        )
    }
}


/// Runs one browser login: bind the callback, present the authorization URL, exchange the code.
enum LoginFlow {
    static let timeout: TimeInterval = 300

    static func run(
        provider: IdentityProvider,
        client: LoginClient,
        http: any IdentityHTTP,
        callback: LoopbackCallback,
        timeout: TimeInterval = LoginFlow.timeout,
        authorization: PKCEAuthorization = .init(),
        present: (URL) throws -> Void
    ) async throws -> StoredSession {
        let url = try authorization.authorizationURL(endpoint: provider.authorizationEndpoint, client: client)
        try present(url)
        let code = try await callback.authorizationCode(state: authorization.state, timeout: timeout)
        return try await TokenEndpoint.exchange(code: code, authorization: authorization, provider: provider, client: client, http: http)
    }
}


struct Login: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "login",
        abstract: "Sign in through the browser and keep the tokens in the macOS Keychain.",
        discussion: """
            Uses the authorization code flow with S256 PKCE and the registered callback \(PKCEAuthorization.redirectURI). \
            Commands for the same --server then use the stored sign-in when no --token-file or --token-stdin is given, \
            and refresh it before it expires. Sign-in requires macOS and an interactive terminal; on Linux, supply \
            tokens with --token-file or --token-stdin. Prints a summary without tokens.
            """
    )
    @OptionGroup var session: SessionOptions
    @Option(help: "OpenID Connect issuer URL of the identity provider, for example https://auth.example/realms/trove-researchers.") var issuer: String
    @Flag(help: "Print the sign-in URL without opening a browser.") var noBrowser = false

    private static func open(_ url: URL) {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // The URL is already printed, so a browser that cannot be opened does not end the login.
        try? process.run()
        #endif
    }

    mutating func run() async throws {
        let store = try SessionOptions.store()
        guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else {
            throw CLIError.interactiveTerminalRequired
        }
        let key = try session.key()
        let issuerURL = try IdentityProvider.endpoint(issuer, allowInsecureLoopback: session.allowInsecureLoopback)
        let http = URLSessionIdentityHTTP()
        let provider = try await IdentityProvider.discover(issuer: issuerURL, allowInsecureLoopback: session.allowInsecureLoopback, http: http)
        let callback = try LoopbackCallback()
        let openBrowser = !noBrowser
        let stored = try await LoginFlow.run(provider: provider, client: session.client, http: http, callback: callback) { url in
            FileHandle.standardError.write(Data("Open this URL in a browser to sign in:\n\(url.absoluteString)\n".utf8))
            if openBrowser {
                Self.open(url)
            }
        }
        let previousRevocation = try await SessionCredentials(store: store, http: http).install(stored, for: key)
        try CLIInput.write(SessionSummary.login(stored, for: key, previousRevocation: previousRevocation))
    }
}
