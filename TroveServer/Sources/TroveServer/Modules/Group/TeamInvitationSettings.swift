//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove
import Vapor


/// The identity that team invitations name and the email domains they may name.
///
/// A deployment whose researchers sign in through an identity provider sets `KEYCLOAK_IDENTITY_CLAIM` to the claim of
/// researcher tokens that holds the account name, such as `preferred_username`, which the researcher realm takes from
/// the provider; invitations then name account names. The claim must come from the identity provider and must not be
/// editable by the account holder, so registered claims and user-editable profile claims are refused. It is a
/// top-level claim of letters, digits, `_` and `-`. Without it, invitations name email addresses, which match only a
/// token whose `email_verified` claim is true. `TEAM_INVITATION_DOMAINS` lists the
/// domains that an invited value with `@` may name; without it, such a value must be the identity of a person who has
/// signed in before.
final class TeamInvitationSettings: Module, Sendable {
    enum Kind: String, Sendable {
        case account
        case email
    }

    /// Claims that the token or the account holder controls, which never name the account.
    static let reservedClaims: Set<String> = [
        // Registered and protocol claims.
        "iss", "sub", "aud", "exp", "nbf", "iat", "jti", "typ", "azp", "sid", "acr", "amr", "auth_time", "scope", "nonce",
        "at_hash", "c_hash", "cnf", "session_state", "client_id", "allowed-origins", "realm_access", "resource_access",
        // Standard profile claims that the account holder can edit. The username claims `preferred_username` and `upn`
        // stay allowed: the researcher realm takes the username from the identity provider and lets nobody change it.
        "email", "email_verified", "name", "given_name", "family_name", "middle_name", "nickname",
        "profile", "picture", "website", "gender", "birthdate", "zoneinfo", "locale", "phone_number", "phone_number_verified",
        "address", "updated_at",
        // Claims that Trove reads for other purposes.
        "roles", "groups", "identity_provider"
    ]

    /// The token claim with the account name, or nil when invitations name email addresses.
    let identityClaim: String?
    /// Lowercase ASCII domains, compared exactly.
    let allowedDomains: [String]

    var kind: Kind {
        identityClaim == nil ? .email : .account
    }

    init(identityClaim: String? = nil, allowedDomains: [String] = []) throws {
        if let identityClaim {
            guard (1...255).contains(identityClaim.utf8.count), !Self.reservedClaims.contains(identityClaim),
                  identityClaim.utf8.allSatisfy({ Self.isClaimNameByte($0) }) else {
                throw ServerError.internalServerError("Invalid KEYCLOAK_IDENTITY_CLAIM")
            }
        }
        guard allowedDomains.count <= 64 else { throw ServerError.internalServerError("Invalid TEAM_INVITATION_DOMAINS") }
        for domain in allowedDomains {
            guard Self.isDomain(domain) else { throw ServerError.internalServerError("Invalid TEAM_INVITATION_DOMAINS") }
        }
        self.identityClaim = identityClaim
        self.allowedDomains = allowedDomains
    }

    /// Reads `KEYCLOAK_IDENTITY_CLAIM` and `TEAM_INVITATION_DOMAINS`. An empty value counts as unset.
    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TeamInvitationSettings {
        let claim = environment["KEYCLOAK_IDENTITY_CLAIM"].flatMap { $0.isEmpty ? nil : $0 }
        let domains = (environment["TEAM_INVITATION_DOMAINS"] ?? "")
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard domains != [""] else {
            return try .init(identityClaim: claim)
        }
        return try .init(identityClaim: claim, allowedDomains: domains)
    }

    /// The invited value as Trove stores and compares it: ASCII only, without surrounding ASCII white space, in ASCII
    /// lowercase. An account name has 1 to 255 printable characters without spaces. An email address has exactly one
    /// `@`, a local part of 1 to 64 characters, a domain, and at most 254 characters. Nil when the value is not valid.
    static func normalized(_ value: String, kind: Kind) -> String? {
        guard value.utf8.allSatisfy({ $0 < 0x80 }) else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}")).lowercased()
        guard trimmed.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            return nil
        }
        switch kind {
        case .account:
            return (1...255).contains(trimmed.utf8.count) ? trimmed : nil
        case .email:
            let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, (1...64).contains(parts[0].utf8.count), !parts[1].isEmpty, trimmed.utf8.count <= 254 else {
                return nil
            }
            return trimmed
        }
    }

    /// The domain of a value with `@`, or nil without one.
    static func domain(of value: String) -> String? {
        value.lastIndex(of: "@").map { String(value[value.index(after: $0)...]) }
    }

    private static func isLowercaseAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isClaimNameByte(_ byte: UInt8) -> Bool {
        isLowercaseAlphanumeric(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || [UInt8(ascii: "_"), UInt8(ascii: "-")].contains(byte)
    }

    /// A lowercase ASCII domain of labels of letters, digits and inner hyphens, with at least two labels.
    private static func isDomain(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && domain.utf8.count <= 253 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { isLowercaseAlphanumeric($0) || $0 == UInt8(ascii: "-") }
        }
    }
}
