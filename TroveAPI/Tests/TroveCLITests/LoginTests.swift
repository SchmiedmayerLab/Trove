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


#if canImport(FoundationNetworking)
import FoundationNetworking


#endif
@testable import TroveCLI


struct LoginTests {
    static let issuer = fixtureURL("https://auth.example/realms/trove")
    static let server = fixtureURL("https://research.example/api/v0")

    static var provider: IdentityProvider {
        .init(
            issuer: issuer,
            authorizationEndpoint: fixtureURL("https://auth.example/realms/trove/protocol/openid-connect/auth"),
            tokenEndpoint: fixtureURL("https://auth.example/realms/trove/protocol/openid-connect/token"),
            revocationEndpoint: fixtureURL("https://auth.example/realms/trove/protocol/openid-connect/revoke")
        )
    }

    private static func fixtureURL(_ value: String) -> URL {
        guard let url = URL(string: value) else {
            preconditionFailure("Invalid test fixture URL")
        }
        return url
    }

    static func session(expiresIn: TimeInterval, refresh: String? = "synthetic-refresh", refreshExpiresIn: TimeInterval? = 1800) -> StoredSession {
        .init(
            provider: provider,
            client: LoginClient.interactive.rawValue,
            accessToken: "synthetic-access",
            accessTokenExpiresAt: Date().addingTimeInterval(expiresIn),
            refreshToken: refresh,
            refreshTokenExpiresAt: refreshExpiresIn.map { Date().addingTimeInterval($0) }
        )
    }

    private static func callback() throws -> (LoopbackCallback, UInt16) {
        for _ in 0..<20 {
            let port = UInt16.random(in: 20_000...60_000)
            if let callback = try? LoopbackCallback(port: port) {
                return (callback, port)
            }
        }
        throw CLIError.callbackUnavailable
    }

    private static func get(_ port: UInt16, _ target: String) async throws -> (Int, String) {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)\(target)"))
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        return (try #require(response as? HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    @Test
    func pkceUsesS256OverAFreshHighEntropyVerifier() throws {
        // RFC 7636 appendix B.
        let known = PKCEAuthorization(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "state")
        #expect(known.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let first = PKCEAuthorization()
        let second = PKCEAuthorization()
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        for value in [first.verifier, first.state] {
            #expect(value.count == 43)
            #expect(value.allSatisfy(alphabet.contains))
        }
        #expect(first.verifier != second.verifier)
        #expect(first.state != second.state)
        #expect(first.verifier != first.state)
    }

    @Test(arguments: LoginClient.allCases)
    func authorizationRequestNamesTheRegisteredClientAndCallback(client: LoginClient) throws {
        let authorization = PKCEAuthorization()
        let url = try authorization.authorizationURL(endpoint: Self.provider.authorizationEndpoint, client: client)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(query == [
            "response_type": "code",
            "client_id": client.rawValue,
            "redirect_uri": "http://127.0.0.1:8765/oauth/callback",
            "scope": "openid",
            "state": authorization.state,
            "code_challenge": authorization.challenge,
            "code_challenge_method": "S256"
        ])
        #expect(!url.absoluteString.contains(authorization.verifier))
    }

    @Test
    func callbackAcceptsOnlyThisLoginsStateAndCode() {
        let state = "expected-state"
        #expect(LoopbackCallback.evaluate(target: "/favicon.ico", state: state) == .ignore)
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback/extra?code=a&state=\(state)", state: state) == .ignore)
        #expect(LoopbackCallback.evaluate(target: "http://other.example/oauth/callback?code=a&state=\(state)", state: state) == .ignore)
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?code=a&state=\(state)", state: state) == .code("a"))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?error=access_denied&state=\(state)", state: state) == .failure(.loginDenied))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?code=a&error=x&state=\(state)", state: state) == .failure(.loginDenied))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?code=a&state=other", state: state) == .failure(.loginFailed))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?code=a", state: state) == .failure(.loginFailed))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?state=\(state)", state: state) == .failure(.loginFailed))
        #expect(LoopbackCallback.evaluate(target: "/oauth/callback?code=&state=\(state)", state: state) == .failure(.loginFailed))
        #expect(
            LoopbackCallback.evaluate(target: "/oauth/callback?code=a&code=b&state=\(state)", state: state) == .failure(.loginFailed)
        )
        #expect(
            LoopbackCallback.evaluate(target: "/oauth/callback?code=a&state=\(state)&state=\(state)", state: state) == .failure(.loginFailed)
        )
    }

    @Test
    func callbackParsesOnlyGetRequestLines() {
        #expect(LoopbackCallback.requestTarget(Data("GET /oauth/callback?code=a HTTP/1.1\r\nHost: x\r\n\r\n".utf8)) == "/oauth/callback?code=a")
        #expect(LoopbackCallback.requestTarget(Data("POST /oauth/callback HTTP/1.1\r\n\r\n".utf8)) == nil)
        #expect(LoopbackCallback.requestTarget(Data("GET /oauth/callback\r\n\r\n".utf8)) == nil)
        #expect(LoopbackCallback.requestTarget(Data("GET oauth HTTP/1.1\r\n\r\n".utf8)) == nil)
        #expect(LoopbackCallback.requestTarget(Data([0xFF, 0xFE])) == nil)
    }

    @Test
    func loopbackListenerIgnoresOtherPathsAndReturnsTheCode() async throws {
        let (callback, port) = try Self.callback()
        #expect(throws: CLIError.callbackUnavailable) {
            _ = try LoopbackCallback(port: port)
        }
        async let code = callback.authorizationCode(state: "expected-state", timeout: 30)
        let (missing, _) = try await Self.get(port, "/favicon.ico")
        #expect(missing == 404)
        let (status, body) = try await Self.get(port, "/oauth/callback?code=synthetic-code&state=expected-state")
        #expect(status == 200)
        #expect(body.contains("Return to the terminal"))
        let returned = try await code
        #expect(returned == "synthetic-code")
    }

    @Test
    func loopbackListenerFailsClosedOnAForeignStateAndTimesOut() async throws {
        let (callback, port) = try Self.callback()
        async let code = callback.authorizationCode(state: "expected-state", timeout: 30)
        let (status, _) = try await Self.get(port, "/oauth/callback?code=synthetic-code&state=forged")
        #expect(status == 400)
        do {
            _ = try await code
            Issue.record("Expected the callback to refuse an unexpected state")
        } catch {
            #expect(error as? CLIError == .loginFailed)
        }

        let (idle, _) = try Self.callback()
        await #expect(throws: CLIError.loginTimedOut) {
            _ = try await idle.authorizationCode(state: "expected-state", timeout: 1)
        }
    }

    @Test
    func loginFlowExchangesTheCallbackCodeWithTheVerifier() async throws {
        let (callback, port) = try Self.callback()
        let http = IdentityHTTPStub([try IdentityHTTPStub.tokens()])
        let authorization = PKCEAuthorization()
        let presented = Mutex<URL?>(nil)
        let flow = Task {
            try await LoginFlow.run(
                provider: Self.provider, client: .draftEditor, http: http, callback: callback, timeout: 30, authorization: authorization
            ) { url in
                presented.withLock { $0 = url }
            }
        }
        var url: URL?
        while url == nil {
            try await Task.sleep(for: .milliseconds(20))
            url = presented.withLock { $0 }
        }
        let query = URLComponents(url: try #require(url), resolvingAgainstBaseURL: false)?.queryItems
        let state = try #require(query?.first { $0.name == "state" }?.value)
        _ = try await Self.get(port, "/oauth/callback?code=synthetic-code&state=\(state)")
        let session = try await flow.value
        #expect(session.client == "trove-draft-editor")
        #expect(session.accessToken == "synthetic-access")
        #expect(session.refreshToken == "synthetic-refresh")
        let request = try #require(http.requests.first)
        #expect(request.url == Self.provider.tokenEndpoint)
        #expect(request.form == [
            "grant_type": "authorization_code",
            "code": "synthetic-code",
            "redirect_uri": PKCEAuthorization.redirectURI,
            "client_id": "trove-draft-editor",
            "code_verifier": authorization.verifier
        ])
    }

    @Test
    func tokenRepliesMustBeBoundedBearerTokens() async throws {
        let replies: [[String: Any]] = [
            ["access_token": "synthetic-access", "token_type": "mac", "expires_in": 300],
            ["access_token": "synthetic access", "token_type": "Bearer", "expires_in": 300],
            ["access_token": "synthetic-access", "token_type": "Bearer", "expires_in": 0],
            ["access_token": "synthetic-access", "token_type": "Bearer", "expires_in": 86_401],
            ["access_token": "synthetic-access", "token_type": "Bearer", "expires_in": 300, "refresh_token": "bad\r\nvalue"],
            ["token_type": "Bearer", "expires_in": 300]
        ]
        for reply in replies {
            let http = IdentityHTTPStub([try IdentityHTTPStub.json(reply)])
            await #expect(throws: CLIError.identityProviderFailed) {
                _ = try await TokenEndpoint.exchange(code: "c", authorization: .init(), provider: Self.provider, client: .interactive, http: http)
            }
        }
        let rejected = IdentityHTTPStub([try IdentityHTTPStub.json(["error": "invalid_grant"], status: 400)])
        await #expect(throws: CLIError.identityProviderFailed) {
            _ = try await TokenEndpoint.exchange(code: "c", authorization: .init(), provider: Self.provider, client: .interactive, http: rejected)
        }
        let offlineReply = try IdentityHTTPStub.json([
            "access_token": "synthetic-access",
            "token_type": "bearer",
            "expires_in": 300,
            "refresh_token": "synthetic-refresh",
            "refresh_expires_in": 0
        ])
        let offline = IdentityHTTPStub([offlineReply])
        let session = try await TokenEndpoint.exchange(
            code: "c", authorization: .init(), provider: Self.provider, client: .interactive, http: offline
        )
        #expect(session.refreshTokenExpiresAt == nil)
        #expect(session.refreshToken == "synthetic-refresh")
    }

    @Test
    func discoveryRequiresTheIssuerAndItsOriginForEveryEndpoint() async throws {
        let base = "https://auth.example/realms/trove/protocol/openid-connect"
        func document(_ changes: [String: Any]) -> [String: Any] {
            [
                "issuer": Self.issuer.absoluteString,
                "authorization_endpoint": "\(base)/auth",
                "token_endpoint": "\(base)/token",
                "revocation_endpoint": "\(base)/revoke",
                "code_challenge_methods_supported": ["plain", "S256"]
            ].merging(changes) { $1 }
        }
        let accepted = IdentityHTTPStub([try IdentityHTTPStub.json(document([:]))])
        let provider = try await IdentityProvider.discover(issuer: Self.issuer, allowInsecureLoopback: false, http: accepted)
        #expect(provider == Self.provider)
        #expect(accepted.requests.first?.url.absoluteString == "https://auth.example/realms/trove/.well-known/openid-configuration")

        let refused: [[String: Any]] = [
            ["issuer": "https://other.example/realms/trove"],
            ["token_endpoint": "https://other.example/token"],
            ["authorization_endpoint": "https://auth.example:8443/auth"],
            ["revocation_endpoint": "http://auth.example/revoke"],
            ["token_endpoint": "https://auth.example/token?debug=1"],
            ["code_challenge_methods_supported": ["plain"]]
        ]
        for change in refused {
            let http = IdentityHTTPStub([try IdentityHTTPStub.json(document(change))])
            await #expect(throws: CLIError.identityProviderFailed) {
                _ = try await IdentityProvider.discover(issuer: Self.issuer, allowInsecureLoopback: false, http: http)
            }
        }
    }

    @Test
    func issuerAcceptsHTTPOnlyOnLoopbackAfterOptIn() throws {
        #expect(try IdentityProvider.endpoint("https://auth.example/realms/trove", allowInsecureLoopback: false) == Self.issuer)
        #expect(try IdentityProvider.endpoint("http://localhost:8180/realms/trove", allowInsecureLoopback: true).host == "localhost")
        for value in ["http://localhost:8180/realms/trove", "http://auth.example/realms/trove"] {
            #expect(throws: CLIError.invalidIssuer) { try IdentityProvider.endpoint(value, allowInsecureLoopback: false) }
        }
        for value in ["http://auth.example/realms/trove", "https://user@auth.example", "https://auth.example?x=1", "ftp://localhost"] {
            #expect(throws: CLIError.invalidIssuer) { try IdentityProvider.endpoint(value, allowInsecureLoopback: true) }
        }
    }
}


extension LoginTests {
    @Test
    func storedTokensAreUsedUntilShortlyBeforeExpiry() async throws {
        let store = MemoryCredentialStore()
        let key = SessionKey(server: Self.server, client: .interactive)
        let http = IdentityHTTPStub([])
        await #expect(throws: CLIError.loginRequired) {
            _ = try await SessionCredentials(store: store, http: http).accessToken(for: key)
        }
        try store.save(Self.session(expiresIn: 240), for: key)
        #expect(try await SessionCredentials(store: store, http: http).accessToken(for: key) == "synthetic-access")
        #expect(http.requests.isEmpty)
        // Another server or client never receives these tokens.
        let otherKeys = [
            SessionKey(server: try #require(URL(string: "https://other.example/api/v0")), client: .interactive),
            SessionKey(server: Self.server, client: .draftEditor)
        ]
        for other in otherKeys {
            await #expect(throws: CLIError.loginRequired) {
                _ = try await SessionCredentials(store: store, http: http).accessToken(for: other)
            }
        }
    }

    @Test
    func expiringTokensAreRefreshedAndRotated() async throws {
        let store = MemoryCredentialStore()
        let key = SessionKey(server: Self.server, client: .interactive)
        try store.save(Self.session(expiresIn: 30), for: key)
        let http = IdentityHTTPStub([try IdentityHTTPStub.tokens(access: "rotated-access", refresh: "rotated-refresh")])
        #expect(try await SessionCredentials(store: store, http: http).accessToken(for: key) == "rotated-access")
        #expect(http.requests.first?.form == ["grant_type": "refresh_token", "refresh_token": "synthetic-refresh", "client_id": "trove-cli"])
        let stored = try #require(try store.load(key))
        #expect(stored.refreshToken == "rotated-refresh")
        #expect(stored.accessTokenExpiresAt > Date().addingTimeInterval(200))

        // A reply without a new refresh token keeps the current one.
        try store.save(Self.session(expiresIn: 0), for: key)
        let unrotated = IdentityHTTPStub([try IdentityHTTPStub.tokens(access: "next-access", refresh: nil)])
        #expect(try await SessionCredentials(store: store, http: unrotated).accessToken(for: key) == "next-access")
        #expect(try store.load(key)?.refreshToken == "synthetic-refresh")
    }

    @Test
    func endedSessionsAreRemovedAndUnavailableProvidersKeepThem() async throws {
        let store = MemoryCredentialStore()
        let key = SessionKey(server: Self.server, client: .interactive)
        for status in [400, 401] {
            try store.save(Self.session(expiresIn: 0), for: key)
            let http = IdentityHTTPStub([try IdentityHTTPStub.json(["error": "invalid_grant"], status: status)])
            await #expect(throws: CLIError.loginRequired) {
                _ = try await SessionCredentials(store: store, http: http).accessToken(for: key)
            }
            #expect(try store.load(key) == nil)
        }
        for session in [Self.session(expiresIn: 0, refresh: nil), Self.session(expiresIn: 0, refreshExpiresIn: -1)] {
            try store.save(session, for: key)
            let http = IdentityHTTPStub([])
            await #expect(throws: CLIError.loginRequired) {
                _ = try await SessionCredentials(store: store, http: http).accessToken(for: key)
            }
            #expect(http.requests.isEmpty)
            #expect(try store.load(key) == nil)
        }
        try store.save(Self.session(expiresIn: 0), for: key)
        let unavailable = IdentityHTTPStub([try IdentityHTTPStub.json([:], status: 503)])
        await #expect(throws: CLIError.identityProviderFailed) {
            _ = try await SessionCredentials(store: store, http: unavailable).accessToken(for: key)
        }
        #expect(try store.load(key) != nil)
    }

    @Test
    func revocationSendsOnlyTheRefreshTokenToTheRevocationEndpoint() async throws {
        let http = IdentityHTTPStub([(200, Data())])
        try await TokenEndpoint.revoke(Self.session(expiresIn: 300), http: http)
        let request = try #require(http.requests.first)
        #expect(request.url == Self.provider.revocationEndpoint)
        #expect(request.form == ["token": "synthetic-refresh", "token_type_hint": "refresh_token", "client_id": "trove-cli"])
        let failing = IdentityHTTPStub([(503, Data())])
        await #expect(throws: CLIError.revocationFailed) {
            try await TokenEndpoint.revoke(Self.session(expiresIn: 300), http: failing)
        }
        await #expect(throws: CLIError.revocationFailed) {
            try await TokenEndpoint.revoke(Self.session(expiresIn: 300, refresh: nil), http: IdentityHTTPStub([]))
        }
    }

    @Test
    func formEncodingEscapesEveryReservedCharacter() {
        #expect(URLSessionIdentityHTTP.encode([("a b", "x+y=z&w/~")]) == "a%20b=x%2By%3Dz%26w%2F~")
    }

    @Test
    func sessionKeysBindTheExactServerAndClient() throws {
        let plain = SessionKey(server: Self.server, client: .interactive)
        let slash = SessionKey(server: try #require(URL(string: "https://research.example/api/v0/")), client: .interactive)
        #expect(plain == slash)
        #expect(plain.account == "trove-cli https://research.example/api/v0")
        #expect(plain != SessionKey(server: try #require(URL(string: "https://research.example/api/v1")), client: .interactive))
        #expect(plain != SessionKey(server: Self.server, client: .draftEditor))
    }

    @Test
    func explicitTokenOptionsTakePrecedenceOverStoredSignIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-cli-login-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("credential")
        try Data("synthetic-file-credential".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let options = try ConnectionOptions.parse(["--server", Self.server.absoluteString, "--token-file", file.path])
        #expect(try await options.bearerToken(endpoint: Self.server, delegated: true) == "synthetic-file-credential")
        let both = try ConnectionOptions.parse(["--server", Self.server.absoluteString, "--token-file", file.path, "--token-stdin"])
        await #expect(throws: CLIError.invalidCredential) {
            _ = try await both.bearerToken(endpoint: Self.server, delegated: false)
        }
        #if !canImport(Security)
        let none = try ConnectionOptions.parse(["--server", Self.server.absoluteString])
        await #expect(throws: CLIError.invalidCredential) {
            _ = try await none.bearerToken(endpoint: Self.server, delegated: false)
        }
        #expect(throws: CLIError.loginUnsupported) { _ = try SessionOptions.store() }
        #endif
    }

    @Test
    func loginAndLogoutParseTheirRequiredOptions() throws {
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(["login", "--server", Self.server.absoluteString]) }
        let login = try #require(
            TroveCommand.parseAsRoot(["login", "--server", Self.server.absoluteString, "--issuer", Self.issuer.absoluteString, "--draft-editor"])
                as? Login
        )
        #expect(login.session.client == .draftEditor)
        #expect(login.issuer == Self.issuer.absoluteString)
        let logout = try #require(TroveCommand.parseAsRoot(["logout", "--server", Self.server.absoluteString]) as? Logout)
        #expect(logout.session.client == .interactive)
        #expect(throws: (any Error).self) {
            try TroveCommand.parseAsRoot(["login", "--server", Self.server.absoluteString, "--issuer", "x", "--token", "secret"])
        }
    }
}


#if os(macOS)
extension CredentialKeychainTests {
    @Test
    func keychainStoresReplacesAndDeletesOneSessionPerServerAndClient() throws {
        let fixture = try CredentialTestKeychain()
        defer { fixture.remove() }
        let store = fixture.store
        let server = LoginTests.server.appending(path: UUID().uuidString)
        let key = SessionKey(server: server, client: .interactive)
        let other = SessionKey(server: server, client: .draftEditor)
        #expect(try store.load(key) == nil)
        var session = LoginTests.session(expiresIn: 300)
        session.accessTokenExpiresAt = Date(timeIntervalSince1970: 1_800_000_000)
        session.refreshTokenExpiresAt = Date(timeIntervalSince1970: 1_800_001_800)
        try store.save(session, for: key)
        #expect(try store.load(key) == session)
        #expect(try store.load(other) == nil)
        session.accessToken = "replaced-access"
        try store.save(session, for: key)
        #expect(try store.load(key)?.accessToken == "replaced-access")
        // A session is stored only under its own client.
        #expect(throws: CLIError.credentialStoreFailed) { try store.save(session, for: other) }
        #expect(try store.delete(key))
        #expect(try store.load(key) == nil)
        #expect(try !store.delete(key))
    }
}
#endif
