//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import JWTKit


struct KeycloakJWTPayload: JWTPayload {
    enum CodingKeys: String, CodingKey {
        case iss, aud, sub, exp, nbf, email, roles, groups, azp, sid
        case identityProvider = "identity_provider"
    }

    var iss: IssuerClaim
    var aud: KeycloakAudience
    var sub: SubjectClaim
    var exp: ExpirationClaim
    var nbf: NotBeforeClaim?
    var email: String
    var roles: [String]
    var groups: [String]? // swiftlint:disable:this discouraged_optional_collection
    var azp: String?
    var sid: String?
    /// Alias of the identity provider through which the session signed in; absent for a password sign-in.
    var identityProvider: String?

    func verify(using algorithm: some JWTAlgorithm) async throws {
        try exp.verifyNotExpired()
        try nbf?.verifyNotBefore()
    }
}
