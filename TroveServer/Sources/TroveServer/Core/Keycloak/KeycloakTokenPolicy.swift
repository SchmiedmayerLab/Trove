//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import JWTKit


/// Trusted deployment configuration, never derived from token claims or headers.
struct KeycloakTokenPolicy: Sendable {
    let researcherIssuer: String
    let participantIssuer: String
    let apiAudience: String
    let algorithm: String

    init(researcherIssuer: String, participantIssuer: String, apiAudience: String, algorithm: String = "RS256") throws {
        guard Self.isTrusted(issuer: researcherIssuer), Self.isTrusted(issuer: participantIssuer),
              !researcherIssuer.utf8.elementsEqual(participantIssuer.utf8),
              !apiAudience.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              apiAudience == apiAudience.trimmingCharacters(in: .whitespacesAndNewlines),
              ["RS256", "HS256"].contains(algorithm) else {
            throw ServerError.internalServerError("Invalid token verification configuration")
        }
        self.researcherIssuer = researcherIssuer
        self.participantIssuer = participantIssuer
        self.apiAudience = apiAudience
        self.algorithm = algorithm
    }

    private static func isTrusted(issuer: String) -> Bool {
        guard let url = URL(string: issuer) else {
            return false
        }
        return (url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(url.host)))
            && url.host != nil && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
    }

    func issuer(of realm: KeycloakRealm) -> String {
        switch realm {
        case .researcher: researcherIssuer
        case .participant: participantIssuer
        }
    }

    /// The realm whose issuer is exactly this value, if any.
    func realm(issuer: String) -> KeycloakRealm? {
        KeycloakRealm.allCases.first { self.issuer(of: $0).utf8.elementsEqual(issuer.utf8) }
    }

    /// Verifies a token whose signature the given realm's keys confirmed.
    func verify(_ payload: KeycloakJWTPayload, from realm: KeycloakRealm) throws {
        guard payload.iss.value.utf8.elementsEqual(issuer(of: realm).utf8),
              payload.aud.value.contains(apiAudience),
              !payload.sub.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServerError.invalidToken
        }
    }
}
