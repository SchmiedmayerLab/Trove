//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import JWTKit
import Logging
import OpenAPIRuntime
import TroveAPIServer


struct AuthMiddleware: ServerMiddleware {
    /// The signing keys of the researcher realm and of the participant realm.
    let researcherKeys: any TokenKeyProvider
    let participantKeys: any TokenKeyProvider
    let tokenPolicy: KeycloakTokenPolicy
    let participantRole: String
    /// Whether a researcher realm account has an active Trove membership.
    let isTeamMember: @Sendable (AuditActor) async throws -> Bool
    let logger: Logger
    let auditConfiguration: AuditConfiguration
    var clientPolicy: KeycloakClientPolicy = .production
    /// The researcher token claim with the account name that team invitations name, or nil when they name email addresses.
    var identityClaim: String?

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        // The native form cannot set Authorization. Its only credential is
        // the operation-scoped, one-use form capability verified by the controller.
        if StudyExportBrowserForm.operations.contains(operationID) {
            guard request.headerFields[.authorization] == nil else { throw ServerError.invalidToken }
            return try await next(request, body, metadata)
        }
        // A deployment confirms the serving commit from outside the cluster without a credential.
        if operationID == Operations.GetSourceRevision.id {
            var response = try await next(request, body, metadata)
            response.0.headerFields[.cacheControl] = "no-store"
            return response
        }
        guard let authHeader = request.headerFields[.authorization] else {
            throw ServerError.missingToken
        }

        guard authHeader.lowercased().hasPrefix("bearer "),
              authHeader.count > 7 else {
            throw ServerError.invalidToken
        }

        let token = String(authHeader.dropFirst(7))

        let (payload, realm) = try await verify(token)
        let authContext = try await makeContext(payload: payload, realm: realm, request: request, operationID: operationID)
        var response = try await AuthContext.$current.withValue(authContext) {
            try await next(request, body, metadata)
        }
        response.0.headerFields[.cacheControl] = "no-store"
        return response
    }

    /// Verifies a bearer token and returns its claims with the realm that issued it.
    private func verify(_ token: String) async throws -> (KeycloakJWTPayload, KeycloakRealm) {
        do {
            // Unverified data only restricts algorithms and selects the issuing realm's keys, never authorizes a request.
            // The signature is then verified with that realm's keys and the issuer against that realm.
            let unverified = try DefaultJWTParser().parse(Array(token.utf8), as: KeycloakJWTPayload.self)
            guard unverified.header.alg == tokenPolicy.algorithm,
                  let keyIdentifier = unverified.header.kid,
                  let realm = tokenPolicy.realm(issuer: unverified.payload.iss.value) else {
                throw ServerError.invalidToken
            }
            let keyProvider = switch realm {
            case .researcher: researcherKeys
            case .participant: participantKeys
            }
            let keyCollection = try await keyProvider.keys(for: keyIdentifier)
            let key = try await keyCollection.getKey(for: JWKIdentifier(string: keyIdentifier), alg: unverified.header.alg)
            guard key.name == tokenPolicy.algorithm else {
                throw ServerError.invalidToken
            }
            let payload = try await keyCollection.verify(token, as: KeycloakJWTPayload.self)
            try tokenPolicy.verify(payload, from: realm)
            try Task.checkCancellation()
            return (payload, realm)
        } catch KeycloakSigningKeys.RefreshError.unavailable {
            logger.error("Signing-key verification temporarily unavailable")
            throw ServerError(status: .serviceUnavailable, title: "Authentication Unavailable", detail: "Try again later")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Verification errors can contain claims. Never include them or the bearer token in diagnostics.
            logger.info("JWT verification failed")
            throw ServerError.invalidToken
        }
    }

    private func makeContext(
        payload: KeycloakJWTPayload, realm: KeycloakRealm, request: HTTPRequest, operationID: String
    ) async throws -> AuthContext {
        guard let clientID = payload.azp else { throw ServerError.invalidToken }
        let access = try clientPolicy.access(for: clientID, in: realm)
        let delegationID: UUID?
        let delegationHeader = HTTPField.Name("Trove-Delegation-ID").flatMap { request.headerFields[$0] }
        switch access {
        case .interactive:
            // Browser sign-out must be able to fence this exact login session.
            if clientID == clientPolicy.dashboardClientID {
                guard let sessionID = payload.sid, KeycloakClientPolicy.acceptsSessionID(sessionID) else {
                    throw ServerError.invalidToken
                }
            }
            guard delegationHeader == nil else { throw ServerError.forbidden }
            delegationID = nil
        case .delegatedDraft:
            guard let delegationHeader, let identifier = UUID(uuidString: delegationHeader),
                  KeycloakClientPolicy.draftPermission(for: operationID) != nil else { throw ServerError.forbidden }
            delegationID = identifier
        }

        // Each realm holds one population; only researcher realm accounts hold Trove memberships.
        let roles = realm.honoredRoles(payload.roles, participantRole: participantRole)
        var member = false
        if realm == .researcher {
            do {
                member = try await isTeamMember(.init(issuer: payload.iss.value, subject: payload.sub.value))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("Team memberships could not be read")
                throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
            }
        }
        return AuthContext(
            issuer: payload.iss.value,
            subject: payload.sub.value,
            email: payload.email,
            roles: roles,
            realm: realm,
            participantRole: participantRole,
            isTeamMember: member,
            auditConfiguration: auditConfiguration,
            executingClientID: clientID,
            clientAccess: access,
            delegationID: delegationID,
            tokenExpiresAt: payload.exp.value,
            sessionID: payload.sid,
            person: .init(
                accountName: identityClaim.flatMap { payload.stringClaims[$0] },
                emailVerified: payload.emailVerified,
                displayName: payload.displayName
            )
        )
    }
}
