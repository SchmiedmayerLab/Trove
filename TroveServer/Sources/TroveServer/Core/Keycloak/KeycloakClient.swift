//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import AsyncHTTPClient
import Foundation
import JWTKit
import Vapor


struct KeycloakGroup: Decodable, Sendable {
    let id: UUID
    let name: String
}

enum KeycloakError: Error, CustomStringConvertible {
    case failedToAuthenticate(statusCode: Int)
    case failedToFetchGroups(statusCode: Int)
    case failedToFetchAuthority(statusCode: Int)

    var description: String {
        switch self {
        case let .failedToAuthenticate(statusCode):
            "Failed to authenticate with Keycloak (HTTP \(statusCode))"
        case let .failedToFetchGroups(statusCode):
            "Failed to fetch groups from Keycloak (HTTP \(statusCode))"
        case let .failedToFetchAuthority(statusCode):
            "Failed to verify current Keycloak authority (HTTP \(statusCode))"
        }
    }
}

struct KeycloakClient: Sendable {
    private enum AuthorityFailure: Error {
        case invalidLocalIdentity
    }

    private struct TokenResponse: Decodable {
        let access_token: String // swiftlint:disable:this identifier_name
    }

    let client: any Client
    let config: KeycloakConfiguration
    private let jwksBody: @Sendable (KeycloakRealm) async throws -> ByteBuffer
    private let authorityDocument: @Sendable (String, String?, Data?) async throws -> Data

    var authorityProvider: GrantorAuthorityProvider {
        makeAuthorityProvider(includeGroups: true)
    }

    var platformAuthorityProvider: GrantorAuthorityProvider {
        makeAuthorityProvider(includeGroups: false)
    }

    init(application: Application, config: KeycloakConfiguration) throws {
        let transport = try application.outboundTransport
        try transport.validateEndpoint(config.url)
        try transport.validateEndpoint(config.researcherIssuer)
        try transport.validateEndpoint(config.participantIssuer)
        let httpClient = application.http.client.shared
        self.client = application.client
        self.config = config
        self.jwksBody = { realm in
            let response = try await httpClient.execute(.init(url: config.jwksURL(of: realm)), timeout: .seconds(5))
            guard response.status == .ok else {
                throw KeycloakSigningKeys.RefreshError.unavailable
            }
            return try await response.body.collect(upTo: 65_536)
        }
        self.authorityDocument = { url, bearer, form in
            var request = HTTPClientRequest(url: url)
            request.method = form == nil ? .GET : .POST
            if let bearer {
                request.headers.add(name: "Authorization", value: "Bearer \(bearer)")
            }
            if let form {
                request.headers.add(name: "Content-Type", value: "application/x-www-form-urlencoded")
                request.body = .bytes(form)
            }
            let response = try await httpClient.execute(request, timeout: .seconds(5))
            guard response.status == .ok else {
                throw KeycloakError.failedToFetchAuthority(statusCode: Int(response.status.code))
            }
            let body = try await response.body.collect(upTo: 262_144)
            return Data(body.readableBytesView)
        }
    }

    private static func encodeSegment(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    func fetchGroups() async throws -> [KeycloakGroup] {
        let token = try await fetchAccessToken()

        let response = try await client.get(URI(string: "\(config.url)/admin/realms/\(config.researcherRealm)/groups?populateHierarchy=false&subGroupsCount=false")) { req in
            req.headers.bearerAuthorization = .init(token: token)
        }

        guard response.status == .ok else {
            throw KeycloakError.failedToFetchGroups(statusCode: Int(response.status.code))
        }

        return try response.content.decode([KeycloakGroup].self)
    }

    func fetchJWKS(of realm: KeycloakRealm) async throws -> JWKS {
        let body = try await jwksBody(realm)
        return try JSONDecoder().decode(JWKS.self, from: Data(body.readableBytesView))
    }

    /// Read-through authority for this operation, never claims cached from token issuance.
    func fetchAuthority(for actor: AuditActor, includeGroups: Bool = true) async throws -> GrantorAuthority {
        struct User: Decodable {
            let id: String
            let enabled: Bool
        }
        struct Role: Decodable {
            let name: String
        }
        // Only researcher accounts carry authority; the admin API reads the researcher realm.
        guard actor.issuer.utf8.elementsEqual(config.researcherIssuer.utf8),
              !actor.subject.isEmpty, actor.subject.utf8.count <= 255 else {
            throw AuthorityFailure.invalidLocalIdentity
        }
        let token = try await authorityToken()
        let base = "\(config.url)/admin/realms/\(Self.encodeSegment(config.researcherRealm))/users/\(Self.encodeSegment(actor.subject))"
        let user: User
        do {
            user = try JSONDecoder().decode(User.self, from: await authorityDocument(base, token, nil))
        } catch KeycloakError.failedToFetchAuthority(statusCode: 404) {
            // Only a 404 from the direct user lookup establishes that this subject is missing.
            return .init(issuer: actor.issuer, subject: actor.subject, enabled: false, roles: [], groups: [])
        }
        guard user.id.utf8.elementsEqual(actor.subject.utf8) else { throw ServerError.forbidden }
        guard user.enabled else {
            return .init(issuer: config.researcherIssuer, subject: user.id, enabled: false, roles: [], groups: [])
        }
        let roles = try JSONDecoder().decode([Role].self, from: await authorityDocument("\(base)/role-mappings/realm/composite", token, nil))
            .map(\.name)
        guard includeGroups else {
            return .init(issuer: config.researcherIssuer, subject: user.id, enabled: true, roles: roles, groups: [])
        }
        var groups: [GrantorAuthority.GroupMembership] = []
        // An explicit bound prevents a malformed upstream from extending authorization indefinitely.
        // Exceeding it fails closed rather than using a truncated set of memberships.
        for page in 0..<10 {
            try Task.checkCancellation()
            let url = "\(base)/groups?first=\(page * 100)&max=100&briefRepresentation=true"
            let memberships = try JSONDecoder().decode([GrantorAuthority.GroupMembership].self, from: await authorityDocument(url, token, nil))
            guard memberships.count <= 100 else { throw ServerError.forbidden }
            groups.append(contentsOf: memberships)
            if memberships.count < 100 {
                return .init(issuer: config.researcherIssuer, subject: user.id, enabled: true, roles: roles, groupMemberships: groups)
            }
        }
        throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Group membership response exceeded its limit")
    }

    /// The identity of the enabled researcher realm account with exactly this user name.
    func researcherAccount(named username: String) async throws -> AuditActor {
        struct User: Decodable {
            let id: String
            let username: String
            let enabled: Bool
        }
        // Keycloak stores user names in lower case.
        let name = username.lowercased()
        let token = try await authorityToken()
        let realm = Self.encodeSegment(config.researcherRealm)
        let url = "\(config.url)/admin/realms/\(realm)/users?username=\(Self.encodeSegment(name))&exact=true&briefRepresentation=true"
        let users = try JSONDecoder().decode([User].self, from: await authorityDocument(url, token, nil))
        let matches = users.filter { $0.username.utf8.elementsEqual(name.utf8) }
        guard matches.count == 1, let user = matches.first, user.enabled, !user.id.isEmpty, user.id.utf8.count <= 255 else {
            throw ServerError.notFound(resource: "Account", identifier: username)
        }
        return .init(issuer: config.researcherIssuer, subject: user.id)
    }

    private func makeAuthorityProvider(includeGroups: Bool) -> GrantorAuthorityProvider {
        .init { actor in
            do {
                return try await fetchAuthority(for: actor, includeGroups: includeGroups)
            } catch AuthorityFailure.invalidLocalIdentity {
                throw ServerError.forbidden
            } catch is CancellationError {
                throw CancellationError()
            } catch let denial as ServerError where !includeGroups && denial.status == .forbidden {
                throw ServerError.forbidden
            } catch {
                // No response body, identity details or credentials escape this boundary.
                throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
            }
        }
    }

    func checkBrowserSession(_ session: StudyExportBrowserDownloads.Session) async throws {
        struct Session: Decodable {
            let id: String
            let start: Int64
            let clients: [String: String]
        }
        guard session.issuer.utf8.elementsEqual(config.researcherIssuer.utf8),
              !session.subject.isEmpty, session.subject.utf8.count <= 255 else {
            throw ServerError.forbidden
        }
        let sessions: [Session]
        do {
            let token = try await authorityToken()
            let user = Self.encodeSegment(session.subject)
            let realm = Self.encodeSegment(config.researcherRealm)
            let url = "\(config.url)/admin/realms/\(realm)/users/\(user)/sessions"
            do {
                sessions = try JSONDecoder().decode([Session].self, from: await authorityDocument(url, token, nil))
            } catch KeycloakError.failedToFetchAuthority(statusCode: 404) {
                sessions = []
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
        }
        guard let current = sessions.first(where: { $0.id.utf8.elementsEqual(session.id.utf8) }),
              current.clients.values.contains(where: { $0.utf8.elementsEqual(session.client.utf8) }) else { throw ServerError.forbidden }
        // Keycloak's UserSessionRepresentation start is Unix time in milliseconds.
        let age = Date().timeIntervalSince1970 - Double(current.start) / 1_000
        guard (-60...StudyExportBrowserDownloads.maximumSessionAge).contains(age) else { throw ServerError.forbidden }
    }

    private func authorityToken() async throws -> String {
        let form = ["grant_type": "client_credentials", "client_id": config.clientId, "client_secret": config.clientSecret]
            .sorted(by: { $0.key < $1.key })
            .map { "\(Self.encodeSegment($0.key))=\(Self.encodeSegment($0.value))" }
            .joined(separator: "&")
        let tokenBody = try await authorityDocument(
            "\(config.url)/realms/\(Self.encodeSegment(config.researcherRealm))/protocol/openid-connect/token", nil, Data(form.utf8)
        )
        return try JSONDecoder().decode(TokenResponse.self, from: tokenBody).access_token
    }

    private func fetchAccessToken() async throws -> String {
        let response = try await client.post(URI(string: "\(config.url)/realms/\(config.researcherRealm)/protocol/openid-connect/token")) { req in
            req.headers.contentType = .urlEncodedForm
            try req.content.encode([
                "grant_type": "client_credentials",
                "client_id": config.clientId,
                "client_secret": config.clientSecret
            ], as: .urlEncodedForm)
        }

        guard response.status == .ok else {
            throw KeycloakError.failedToAuthenticate(statusCode: Int(response.status.code))
        }

        let tokenResponse = try response.content.decode(TokenResponse.self)
        return tokenResponse.access_token
    }
}
