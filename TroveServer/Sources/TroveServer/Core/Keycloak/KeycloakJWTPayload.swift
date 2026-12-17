//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import JWTKit


/// A claim name that is read at run time.
private struct ClaimName: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}


struct KeycloakJWTPayload: JWTPayload {
    var iss: IssuerClaim
    var aud: KeycloakAudience
    var sub: SubjectClaim
    var exp: ExpirationClaim
    var nbf: NotBeforeClaim?
    var email: String
    /// Realm roles. Keycloak omits the claim for an account without realm roles, which is read as no roles.
    var roles: [String]
    var azp: String?
    var sid: String?
    /// Whether the account's email address is verified; absent counts as unverified.
    var emailVerified = false
    var name: String?
    var givenName: String?
    var familyName: String?
    /// Every claim with a string value, so the configured account name claim can be read by name.
    var stringClaims: [String: String] = [:]

    func verify(using algorithm: some JWTAlgorithm) async throws {
        try exp.verifyNotExpired()
        try nbf?.verifyNotBefore()
    }
}


extension KeycloakJWTPayload {
    enum CodingKeys: String, CodingKey {
        case iss, aud, sub, exp, nbf, email, roles, azp, sid, name
        case emailVerified = "email_verified"
        case givenName = "given_name"
        case familyName = "family_name"
    }

    /// The display name from `name`, or else from `given_name` and `family_name`.
    var displayName: String? {
        if let name, !name.isEmpty {
            return name
        }
        let parts = [givenName, familyName].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        iss = try container.decode(IssuerClaim.self, forKey: .iss)
        aud = try container.decode(KeycloakAudience.self, forKey: .aud)
        sub = try container.decode(SubjectClaim.self, forKey: .sub)
        exp = try container.decode(ExpirationClaim.self, forKey: .exp)
        nbf = try container.decodeIfPresent(NotBeforeClaim.self, forKey: .nbf)
        email = try container.decode(String.self, forKey: .email)
        roles = try container.decodeIfPresent([String].self, forKey: .roles) ?? []
        azp = try container.decodeIfPresent(String.self, forKey: .azp)
        sid = try container.decodeIfPresent(String.self, forKey: .sid)
        emailVerified = (try? container.decodeIfPresent(Bool.self, forKey: .emailVerified)) == true
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        givenName = try? container.decodeIfPresent(String.self, forKey: .givenName)
        familyName = try? container.decodeIfPresent(String.self, forKey: .familyName)
        let claims = try decoder.container(keyedBy: ClaimName.self)
        for key in claims.allKeys {
            if let value = try? claims.decode(String.self, forKey: key) {
                stringClaims[key.stringValue] = value
            }
        }
    }

    func encode(to encoder: any Encoder) throws {
        var claims = encoder.container(keyedBy: ClaimName.self)
        for (name, value) in stringClaims {
            try claims.encode(value, forKey: .init(stringValue: name))
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(iss, forKey: .iss)
        try container.encode(aud, forKey: .aud)
        try container.encode(sub, forKey: .sub)
        try container.encode(exp, forKey: .exp)
        try container.encodeIfPresent(nbf, forKey: .nbf)
        try container.encode(email, forKey: .email)
        try container.encode(roles, forKey: .roles)
        try container.encodeIfPresent(azp, forKey: .azp)
        try container.encodeIfPresent(sid, forKey: .sid)
        try container.encode(emailVerified, forKey: .emailVerified)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(givenName, forKey: .givenName)
        try container.encodeIfPresent(familyName, forKey: .familyName)
    }
}
