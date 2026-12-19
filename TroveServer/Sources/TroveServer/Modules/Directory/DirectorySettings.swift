//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// The site values of an LDAP directory that completes and checks the identities of team invitations.
///
/// `DIRECTORY_URL` turns the lookup on. It is `ldaps://host[:port]` for TLS from the first byte, or `ldap://host[:port]`,
/// which the lookup always upgrades with StartTLS before it binds; it never binds without TLS. `DIRECTORY_BIND_DN` and
/// the password in the file `DIRECTORY_BIND_PASSWORD_FILE` are the application's credential for a simple bind, and
/// `DIRECTORY_SEARCH_BASE` is the subtree to search. `DIRECTORY_IDENTITY_ATTRIBUTE` holds the value that invitations
/// name (default `uid`), `DIRECTORY_NAME_ATTRIBUTE` the name (default `displayName`), `DIRECTORY_EMAIL_ATTRIBUTE` the
/// email address (default `mail`), and `DIRECTORY_OBJECT_CLASS` the object class of people (default `person`).
/// `DIRECTORY_RESULT_FIELDS` lists the fields that results may contain besides the identity: `name`, `email`, both or
/// none (the default). The lookup neither requests nor matches an attribute outside these fields.
struct DirectorySettings: Sendable, Equatable {
    enum Field: String, Sendable, CaseIterable {
        case name
        case email
    }

    enum Security: Sendable, Equatable {
        /// TLS from the first byte (`ldaps`).
        case tls
        /// StartTLS before the bind (`ldap`).
        case startTLS
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let variables = [
        "DIRECTORY_URL", "DIRECTORY_BIND_DN", "DIRECTORY_BIND_PASSWORD_FILE", "DIRECTORY_SEARCH_BASE", "DIRECTORY_IDENTITY_ATTRIBUTE",
        "DIRECTORY_NAME_ATTRIBUTE", "DIRECTORY_EMAIL_ATTRIBUTE", "DIRECTORY_OBJECT_CLASS", "DIRECTORY_RESULT_FIELDS"
    ]

    let host: String
    let port: Int
    let security: Security
    let bindDN: String
    let password: [UInt8]
    let searchBase: String
    let identityAttribute: String
    let nameAttribute: String
    let emailAttribute: String
    let objectClass: String
    let fields: Set<Field>

    init(
        url: String,
        bindDN: String,
        password: [UInt8],
        searchBase: String,
        identityAttribute: String = "uid",
        nameAttribute: String = "displayName",
        emailAttribute: String = "mail",
        objectClass: String = "person",
        fields: Set<Field> = []
    ) throws {
        guard let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(), let host = components.host,
              Self.isHost(host), components.user == nil, components.password == nil, components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil else {
            throw Failure(description: "DIRECTORY_URL must be ldaps://host[:port] or ldap://host[:port]")
        }
        switch scheme {
        case "ldaps": (security, port) = (.tls, components.port ?? 636)
        case "ldap": (security, port) = (.startTLS, components.port ?? 389)
        default: throw Failure(description: "DIRECTORY_URL must be ldaps://host[:port] or ldap://host[:port]")
        }
        guard (1...65_535).contains(port) else { throw Failure(description: "Invalid DIRECTORY_URL port") }
        guard Self.isDistinguishedName(bindDN) else { throw Failure(description: "Invalid DIRECTORY_BIND_DN") }
        // A simple bind with an empty password is an unauthenticated bind (RFC 4513, section 5.1.2).
        guard (1...4096).contains(password.count) else { throw Failure(description: "The directory password must have 1 to 4096 bytes") }
        guard Self.isDistinguishedName(searchBase) else { throw Failure(description: "Invalid DIRECTORY_SEARCH_BASE") }
        for (name, value) in [
            ("DIRECTORY_IDENTITY_ATTRIBUTE", identityAttribute), ("DIRECTORY_NAME_ATTRIBUTE", nameAttribute),
            ("DIRECTORY_EMAIL_ATTRIBUTE", emailAttribute), ("DIRECTORY_OBJECT_CLASS", objectClass)
        ] where !Self.isDescriptor(value) {
            throw Failure(description: "Invalid \(name)")
        }
        self.host = host.lowercased()
        self.bindDN = bindDN
        self.password = password
        self.searchBase = searchBase
        self.identityAttribute = identityAttribute
        self.nameAttribute = nameAttribute
        self.emailAttribute = emailAttribute
        self.objectClass = objectClass
        self.fields = fields
    }

    /// The configured directory, or nil when `DIRECTORY_URL` is unset. Any other directory value without it is refused.
    /// An empty value counts as unset.
    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> DirectorySettings? {
        let values = environment.filter { variables.contains($0.key) && !$0.value.isEmpty }
        guard let url = values["DIRECTORY_URL"] else {
            guard values.isEmpty else { throw Failure(description: "Directory values require DIRECTORY_URL") }
            return nil
        }
        guard let bindDN = values["DIRECTORY_BIND_DN"], let passwordFile = values["DIRECTORY_BIND_PASSWORD_FILE"],
              let searchBase = values["DIRECTORY_SEARCH_BASE"] else {
            throw Failure(description: "DIRECTORY_URL requires DIRECTORY_BIND_DN, DIRECTORY_BIND_PASSWORD_FILE and DIRECTORY_SEARCH_BASE")
        }
        var fields: Set<Field> = []
        for value in (values["DIRECTORY_RESULT_FIELDS"] ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            guard let field = Field(rawValue: value) else { throw Failure(description: "DIRECTORY_RESULT_FIELDS lists name and email only") }
            fields.insert(field)
        }
        return try .init(
            url: url,
            bindDN: bindDN,
            password: try password(file: passwordFile),
            searchBase: searchBase,
            identityAttribute: values["DIRECTORY_IDENTITY_ATTRIBUTE"] ?? "uid",
            nameAttribute: values["DIRECTORY_NAME_ATTRIBUTE"] ?? "displayName",
            emailAttribute: values["DIRECTORY_EMAIL_ATTRIBUTE"] ?? "mail",
            objectClass: values["DIRECTORY_OBJECT_CLASS"] ?? "person",
            fields: fields
        )
    }

    /// The password from a secret file, without one trailing line break.
    static func password(file path: String) throws -> [UInt8] {
        guard path.hasPrefix("/"), let handle = FileHandle(forReadingAtPath: path) else {
            throw Failure(description: "DIRECTORY_BIND_PASSWORD_FILE must name a readable file by its absolute path")
        }
        defer { try? handle.close() }
        var bytes = [UInt8]((try? handle.read(upToCount: 4098)) ?? Data())
        if bytes.last == UInt8(ascii: "\n") { bytes.removeLast() }
        if bytes.last == UInt8(ascii: "\r") { bytes.removeLast() }
        return bytes
    }

    /// An attribute description or object class: a descriptor of a letter followed by letters, digits and hyphens, or
    /// a numeric object identifier (RFC 4512, section 1.4).
    static func isDescriptor(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count), let first = bytes.first else {
            return false
        }
        if isLetter(first) {
            return bytes.allSatisfy { isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "-") }
        }
        let arcs = value.split(separator: ".", omittingEmptySubsequences: false)
        return arcs.count >= 2 && arcs.allSatisfy { arc in
            !arc.isEmpty && arc.utf8.allSatisfy(isDigit) && (arc == "0" || arc.first != "0")
        }
    }

    /// A printable distinguished name of at most 1024 bytes without control characters. The directory checks its syntax.
    private static func isDistinguishedName(_ value: String) -> Bool {
        (1...1024).contains(value.utf8.count) && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && value.contains("=")
    }

    /// A DNS name or an IPv4 address. IPv6 literals are not supported.
    private static func isHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return (1...253).contains(host.utf8.count) && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == UInt8(ascii: "-") }
        }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

extension DirectorySettings: CustomStringConvertible {
    /// Omits the password.
    var description: String {
        "DirectorySettings(host: \(host), port: \(port), security: \(security), searchBase: \(searchBase))"
    }
}
