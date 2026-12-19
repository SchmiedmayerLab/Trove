//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOSSL


/// The directory over LDAPv3 with a new TLS session for each request.
struct LDAPDirectory: PeopleDirectory {
    /// Each request ends within this time, including the connection, TLS, the bind and the search.
    static let timeout: TimeAmount = .seconds(5)

    let settings: DirectorySettings
    let kind: TeamInvitationSettings.Kind
    let context: NIOSSLContext
    let group: any EventLoopGroup

    /// The attributes the lookup requests and matches: the identity and the allowed fields.
    var attributes: [String] {
        [settings.identityAttribute]
            + (settings.fields.contains(.name) ? [settings.nameAttribute] : [])
            + (settings.fields.contains(.email) ? [settings.emailAttribute] : [])
    }

    /// Reads the trust roots of `tls` once for all requests.
    init(settings: DirectorySettings, kind: TeamInvitationSettings.Kind, tls: TLSConfiguration, group: any EventLoopGroup) throws {
        self.settings = settings
        self.kind = kind
        self.context = try NIOSSLContext(configuration: tls)
        self.group = group
    }

    /// People of the object class whose identity or email address starts with the query, or whose name contains each
    /// of its words in order. Only allowed fields take part.
    func searchFilter(_ query: String) -> LDAPMessage.Filter {
        var alternatives: [LDAPMessage.Filter] = [.substrings(attribute: settings.identityAttribute, initial: query, any: [], final: nil)]
        if settings.fields.contains(.email) {
            alternatives.append(.substrings(attribute: settings.emailAttribute, initial: query, any: [], final: nil))
        }
        let words = query.split(whereSeparator: { $0 == " " }).map(String.init)
        if settings.fields.contains(.name), !words.isEmpty {
            alternatives.append(.substrings(attribute: settings.nameAttribute, initial: nil, any: words, final: nil))
        }
        return .and([.equality(attribute: "objectClass", value: settings.objectClass), .or(alternatives)])
    }

    func lookUpFilter(_ identity: String) -> LDAPMessage.Filter {
        .and([.equality(attribute: "objectClass", value: settings.objectClass), .equality(attribute: settings.identityAttribute, value: identity)])
    }

    func search(_ query: String, limit: Int) async throws -> [DirectoryPerson] {
        try await run(filter: searchFilter(query), limit: limit)
    }

    func lookUp(_ identity: String) async throws -> DirectoryPerson? {
        try await run(filter: lookUpFilter(identity), limit: 2).first { $0.identity == identity }
    }

    private func run(filter: LDAPMessage.Filter, limit: Int) async throws -> [DirectoryPerson] {
        let connection = try await LDAPConnection.open(
            settings: settings, context: context, group: group, deadline: .now() + Self.timeout
        )
        defer { connection.close() }
        let close = connection.closer
        return try await withTaskCancellationHandler {
            let search = LDAPMessage.Search(
                base: settings.searchBase,
                filter: filter,
                attributes: attributes,
                sizeLimit: limit,
                timeLimitSeconds: Int(Self.timeout.nanoseconds / 1_000_000_000)
            )
            let id = try await connection.send { LDAPMessage.searchRequest(id: $0, search) }
            var people: [DirectoryPerson] = []
            var entries = 0
            while true {
                switch try await connection.response(to: id) {
                case .entry(let entry):
                    // The search asks for at most `limit` entries; a directory that sends many more is not read further.
                    entries += 1
                    guard entries <= limit + 10 else {
                        throw LDAPMessage.Failure.malformed
                    }
                    if people.count < limit, let person = person(from: entry), !people.contains(where: { $0.identity == person.identity }) {
                        people.append(person)
                    }
                case .reference, .bind, .extended:
                    continue
                case .searchDone(let code):
                    // A search that matches more people than the limit ends with the size limit and the entries sent.
                    guard code == LDAPMessage.success || code == LDAPMessage.sizeLimitExceeded else {
                        throw LDAPMessage.Failure.result(code: code)
                    }
                    return people
                }
            }
        } onCancel: {
            close()
        }
    }

    /// The person of an entry, or nil when its identity is missing or not a valid identity of the deployment's kind.
    /// Fields outside the allowed set are dropped even when the directory sends them.
    func person(from entry: LDAPMessage.Entry) -> DirectoryPerson? {
        func value(_ attribute: String) -> String? {
            entry.attributes[attribute.lowercased()]?.lazy.compactMap { String(validating: $0, as: UTF8.self) }.first
        }
        guard let identity = value(settings.identityAttribute).flatMap({ TeamInvitationSettings.normalized($0, kind: kind) }) else {
            return nil
        }
        let name = settings.fields.contains(.name) ? value(settings.nameAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let email = settings.fields.contains(.email)
            ? value(settings.emailAttribute).flatMap { TeamInvitationSettings.normalized($0, kind: .email) }
            : nil
        return DirectoryPerson(
            identity: identity,
            displayName: name.flatMap { (1...255).contains($0.utf8.count) ? $0 : nil },
            email: email
        )
    }
}
