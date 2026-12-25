//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation


#if canImport(FoundationNetworking)
import FoundationNetworking


#endif


/// The public OAuth clients registered for the CLI. Neither has a client secret.
enum LoginClient: String, CaseIterable, Sendable {
    /// Interactive researcher access.
    case interactive = "trove-cli"
    /// Draft access only through a study delegation selected with `--delegation`.
    case draftEditor = "trove-draft-editor"
}


/// One authorization-code login with S256 PKCE, bound to the registered loopback callback.
struct PKCEAuthorization: Sendable {
    static let redirectURI = "http://127.0.0.1:\(LoopbackCallback.port)\(LoopbackCallback.path)"

    let verifier: String
    let challenge: String
    let state: String

    init() {
        self.init(verifier: Self.randomToken(), state: Self.randomToken())
    }

    init(verifier: String, state: String) {
        self.verifier = verifier
        self.challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        self.state = state
    }

    /// 32 random bytes as unpadded base64url: 43 characters, within RFC 7636's verifier limits.
    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func authorizationURL(endpoint: URL, client: LoginClient) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw CLIError.identityProviderFailed
        }
        components.queryItems = (components.queryItems ?? []) + [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: client.rawValue),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "scope", value: "openid"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256")
        ]
        guard let url = components.url else {
            throw CLIError.identityProviderFailed
        }
        return url
    }
}


/// The identity provider endpoints a login uses, read from its OpenID Connect discovery document.
struct IdentityProvider: Codable, Equatable, Sendable {
    let issuer: URL
    let authorizationEndpoint: URL
    let tokenEndpoint: URL
    let revocationEndpoint: URL?

    /// HTTPS is required. Plain HTTP is accepted only on the loopback interface after an explicit opt-in;
    /// `localhost` is included because local identity providers issue tokens for that name.
    static func endpoint(_ value: String, allowInsecureLoopback: Bool) throws -> URL {
        guard let components = URLComponents(string: value),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else {
            throw CLIError.invalidIssuer
        }
        let secure = components.scheme?.lowercased() == "https"
        let loopback = ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
        guard secure || (allowInsecureLoopback && components.scheme == "http" && loopback) else {
            throw CLIError.invalidIssuer
        }
        return url
    }

    /// Every endpoint must belong to the issuer's origin, so a discovery document cannot send codes,
    /// verifiers or refresh tokens elsewhere.
    static func discover(issuer: URL, allowInsecureLoopback: Bool, http: any IdentityHTTP) async throws -> Self {
        struct Discovery: Decodable {
            let issuer: String
            let authorization_endpoint: String // swiftlint:disable:this identifier_name
            let token_endpoint: String // swiftlint:disable:this identifier_name
            let revocation_endpoint: String? // swiftlint:disable:this identifier_name
            // An absent capability list is allowed; an explicitly empty list does not support S256.
            let code_challenge_methods_supported: [String]? // swiftlint:disable:this identifier_name discouraged_optional_collection
        }
        let base = issuer.absoluteString.hasSuffix("/") ? String(issuer.absoluteString.dropLast()) : issuer.absoluteString
        guard let url = URL(string: base + "/.well-known/openid-configuration") else {
            throw CLIError.invalidIssuer
        }
        let (status, data) = try await http.get(url)
        guard status == 200, let document = try? JSONDecoder().decode(Discovery.self, from: data) else {
            throw CLIError.identityProviderFailed
        }
        guard document.issuer == issuer.absoluteString,
              document.code_challenge_methods_supported.map({ $0.contains("S256") }) ?? true else {
            throw CLIError.identityProviderFailed
        }
        func sameOrigin(_ value: String) throws -> URL {
            let url = try endpoint(value, allowInsecureLoopback: allowInsecureLoopback)
            guard url.scheme?.lowercased() == issuer.scheme?.lowercased(), url.host?.lowercased() == issuer.host?.lowercased(),
                  url.port == issuer.port else {
                throw CLIError.identityProviderFailed
            }
            return url
        }
        do {
            return try .init(
                issuer: issuer,
                authorizationEndpoint: sameOrigin(document.authorization_endpoint),
                tokenEndpoint: sameOrigin(document.token_endpoint),
                revocationEndpoint: document.revocation_endpoint.map(sameOrigin)
            )
        } catch {
            throw CLIError.identityProviderFailed
        }
    }
}


/// The tokens of one login, kept only in the platform's secure credential store.
struct StoredSession: Codable, Equatable, Sendable {
    let provider: IdentityProvider
    let client: String
    var accessToken: String
    var accessTokenExpiresAt: Date
    var refreshToken: String?
    var refreshTokenExpiresAt: Date?

    /// A hint for avoiding unsafe revocation of an existing Keycloak client session.
    /// The decoded claim is never used to authenticate or authorize an API operation.
    var refreshSessionID: String? {
        struct Claims: Decodable {
            let sid: String
        }
        guard let refreshToken else {
            return nil
        }
        let parts = refreshToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[2].isEmpty else {
            return nil
        }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - payload.utf8.count % 4) % 4
        payload += String(repeating: "=", count: padding)
        guard let bytes = Data(base64Encoded: payload),
              let claims = try? JSONDecoder().decode(Claims.self, from: bytes), !claims.sid.isEmpty else {
            return nil
        }
        return claims.sid
    }

    func isUsableRecord(for key: SessionKey) -> Bool {
        func validToken(_ value: String) -> Bool {
            (try? CredentialInput.token(from: Data(value.utf8))) == value
        }
        let issuer = provider.issuer
        let endpoints = [issuer, provider.authorizationEndpoint, provider.tokenEndpoint] + [provider.revocationEndpoint].compactMap { $0 }
        return client == key.client.rawValue && validToken(accessToken) && refreshToken.map(validToken) != false
            && (refreshToken != nil || refreshTokenExpiresAt == nil)
            && endpoints.allSatisfy { url in
                (try? IdentityProvider.endpoint(url.absoluteString, allowInsecureLoopback: true)) != nil
                    && url.scheme?.lowercased() == issuer.scheme?.lowercased()
                    && url.host?.lowercased() == issuer.host?.lowercased() && url.port == issuer.port
            }
    }
}


/// Form posts and discovery reads against the identity provider.
protocol IdentityHTTP: Sendable {
    func get(_ url: URL) async throws -> (Int, Data)
    func post(_ url: URL, form: [(String, String)]) async throws -> (Int, Data)
}


/// Identity-provider requests with no cookies, cache or redirects, and bounded replies.
struct URLSessionIdentityHTTP: IdentityHTTP {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    static func encode(_ form: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return form.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }
        .joined(separator: "&")
    }

    func get(_ url: URL) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await send(request)
    }

    func post(_ url: URL, form: [(String, String)]) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.encode(form).utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (Int, Data) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, data.count <= 262_144 else {
                throw CLIError.identityProviderFailed
            }
            return (http.statusCode, data)
        } catch {
            // Transport errors can include request details; report only the category.
            throw CLIError.identityProviderFailed
        }
    }
}


enum TokenEndpoint {
    private struct Response: Decodable {
        let access_token: String // swiftlint:disable:this identifier_name
        let token_type: String // swiftlint:disable:this identifier_name
        let expires_in: Int // swiftlint:disable:this identifier_name
        let refresh_token: String? // swiftlint:disable:this identifier_name
        let refresh_expires_in: Int? // swiftlint:disable:this identifier_name
    }

    static func exchange(
        code: String,
        authorization: PKCEAuthorization,
        provider: IdentityProvider,
        client: LoginClient,
        http: any IdentityHTTP,
        now: Date = Date()
    ) async throws -> StoredSession {
        let (status, data) = try await http.post(provider.tokenEndpoint, form: [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", PKCEAuthorization.redirectURI),
            ("client_id", client.rawValue),
            ("code_verifier", authorization.verifier)
        ])
        guard status == 200 else {
            throw CLIError.identityProviderFailed
        }
        return try session(from: data, provider: provider, client: client.rawValue, previous: nil, now: now)
    }

    /// Returns nil when the identity provider rejects the refresh token, so the caller removes the session.
    static func refresh(_ session: StoredSession, http: any IdentityHTTP, now: Date = Date()) async throws -> StoredSession? {
        guard let refreshToken = session.refreshToken, session.refreshTokenExpiresAt.map({ $0 > now }) ?? true else {
            return nil
        }
        let (status, data) = try await http.post(session.provider.tokenEndpoint, form: [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", session.client)
        ])
        switch status {
        case 200:
            return try Self.session(from: data, provider: session.provider, client: session.client, previous: session, now: now)
        case 400, 401:
            struct OAuthError: Decodable { let error: String }
            guard (try? JSONDecoder().decode(OAuthError.self, from: data))?.error == "invalid_grant" else {
                throw CLIError.identityProviderFailed
            }
            return nil
        default:
            throw CLIError.identityProviderFailed
        }
    }

    /// Revokes the refresh token, which ends the identity-provider session it belongs to.
    static func revoke(_ session: StoredSession, http: any IdentityHTTP) async throws {
        guard let endpoint = session.provider.revocationEndpoint, let refreshToken = session.refreshToken else {
            throw CLIError.revocationFailed
        }
        let (status, _) = try await http.post(endpoint, form: [
            ("token", refreshToken),
            ("token_type_hint", "refresh_token"),
            ("client_id", session.client)
        ])
        guard status == 200 else {
            throw CLIError.revocationFailed
        }
    }

    private static func session(
        from data: Data, provider: IdentityProvider, client: String, previous: StoredSession?, now: Date
    ) throws -> StoredSession {
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.token_type.lowercased() == "bearer",
              (1...86_400).contains(response.expires_in) else {
            throw CLIError.identityProviderFailed
        }
        do {
            let access = try CredentialInput.token(from: Data(response.access_token.utf8))
            let refresh = try response.refresh_token.map { try CredentialInput.token(from: Data($0.utf8)) } ?? previous?.refreshToken
            // Keycloak reports 0 for a refresh token without its own expiry.
            let refreshExpiry: Date?
            if let seconds = response.refresh_expires_in {
                guard seconds >= 0 else { throw CLIError.identityProviderFailed }
                refreshExpiry = seconds == 0 ? nil : now.addingTimeInterval(TimeInterval(seconds))
            } else {
                refreshExpiry = refresh == previous?.refreshToken ? previous?.refreshTokenExpiresAt : nil
            }
            return StoredSession(
                provider: provider,
                client: client,
                accessToken: access,
                accessTokenExpiresAt: now.addingTimeInterval(TimeInterval(response.expires_in)),
                refreshToken: refresh,
                refreshTokenExpiresAt: refresh == nil ? nil : refreshExpiry
            )
        } catch {
            throw CLIError.identityProviderFailed
        }
    }
}
