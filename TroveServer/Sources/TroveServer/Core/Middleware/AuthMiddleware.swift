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
    let keyProvider: any TokenKeyProvider
    let tokenPolicy: KeycloakTokenPolicy
    let researcherRole: String
    let participantRole: String
    let logger: Logger
    let auditConfiguration: AuditConfiguration
    var clientPolicy: KeycloakClientPolicy = .production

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

        let payload: KeycloakJWTPayload
        do {
            // Unverified data is used only to restrict algorithms, never to authorize a request.
            let header = try DefaultJWTParser().parse(Array(token.utf8), as: KeycloakJWTPayload.self).header
            guard header.alg == tokenPolicy.algorithm,
                  let keyIdentifier = header.kid else {
                throw ServerError.invalidToken
            }
            let keyCollection = try await keyProvider.keys(for: keyIdentifier)
            let key = try await keyCollection.getKey(for: JWKIdentifier(string: keyIdentifier), alg: header.alg)
            guard key.name == tokenPolicy.algorithm else {
                throw ServerError.invalidToken
            }
            payload = try await keyCollection.verify(token, as: KeycloakJWTPayload.self)
            try tokenPolicy.verify(payload)
            try Task.checkCancellation()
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

        let authContext = try makeContext(payload: payload, request: request, operationID: operationID)
        var response = try await AuthContext.$current.withValue(authContext) {
            try await next(request, body, metadata)
        }
        response.0.headerFields[.cacheControl] = "no-store"
        return response
    }

    private func makeContext(payload: KeycloakJWTPayload, request: HTTPRequest, operationID: String) throws -> AuthContext {
        guard let clientID = payload.azp else { throw ServerError.invalidToken }
        let access = try clientPolicy.access(for: clientID)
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

        // Authority beyond the participant role requires a session from the configured identity provider.
        // Live checks of administrators and grantors start from this context, so they are bound as well.
        let bound = clientPolicy.isBound(sessionIdentityProvider: payload.identityProvider)
        return AuthContext(
            issuer: payload.iss.value,
            subject: payload.sub.value,
            email: payload.email,
            roles: bound ? payload.roles : payload.roles.filter { $0 == participantRole },
            groups: bound ? (payload.groups ?? []) : [],
            researcherRole: researcherRole,
            participantRole: participantRole,
            auditConfiguration: auditConfiguration,
            executingClientID: clientID,
            clientAccess: access,
            delegationID: delegationID,
            tokenExpiresAt: payload.exp.value,
            sessionID: payload.sid
        )
    }
}
