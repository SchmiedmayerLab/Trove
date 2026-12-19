//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Testing
@testable import TroveServer
import Vapor


/// The LDAP directory against the disposable OpenLDAP directory of `TroveServer/tools/test-directory/start.sh`, with
/// LDAPS on `TROVE_TEST_DIRECTORY_LDAPS_PORT`, StartTLS on `TROVE_TEST_DIRECTORY_LDAP_PORT` and its test authority in
/// `TROVE_TEST_DIRECTORY_CA_FILE`.
@Suite(.enabled(if: Environment.get("TROVE_TEST_DIRECTORY_LDAPS_PORT") != nil, "Requires the test directory"))
struct DirectoryLDAPTests {
    static let bindDN = "cn=trove,ou=applications,dc=example,dc=org"
    static let password = Array("synthetic-directory-password".utf8)

    static func directory(
        startTLS: Bool = false,
        host: String = "localhost",
        password: [UInt8] = password,
        fields: Set<DirectorySettings.Field> = [.name, .email],
        trusted: Bool = true
    ) throws -> LDAPDirectory {
        let port = try #require(Environment.get(startTLS ? "TROVE_TEST_DIRECTORY_LDAP_PORT" : "TROVE_TEST_DIRECTORY_LDAPS_PORT"))
        let settings = try DirectorySettings(
            url: "\(startTLS ? "ldap" : "ldaps")://\(host):\(port)",
            bindDN: bindDN,
            password: password,
            searchBase: "dc=example,dc=org",
            fields: fields
        )
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        if trusted {
            tls.trustRoots = .file(try #require(Environment.get("TROVE_TEST_DIRECTORY_CA_FILE")))
        }
        return try LDAPDirectory(settings: settings, kind: .account, tls: tls, group: MultiThreadedEventLoopGroup.singleton)
    }

    @Test(arguments: [false, true])
    func findsPeopleByNamePrefixAndEmail(startTLS: Bool) async throws {
        let directory = try Self.directory(startTLS: startTLS)
        let byName = try await directory.search("jane d", limit: 10)
        #expect(byName == [DirectoryPerson(identity: "jdoe", displayName: "Jane Doe", email: "jdoe@example.org")])
        let byPrefix = try await directory.search("jro", limit: 10)
        #expect(byPrefix.map(\.identity) == ["jroe"])
        let byEmail = try await directory.search("asmith@", limit: 10)
        #expect(byEmail.isEmpty)
        let byEmailPrefix = try await directory.search("jdoe@exa", limit: 10)
        #expect(byEmailPrefix.map(\.identity) == ["jdoe"])
        // The group named after Jane is not a person.
        #expect(try await directory.search("jane", limit: 10).map(\.identity) == ["jdoe"])
        #expect(try await directory.lookUp("jdoe")?.displayName == "Jane Doe")
        #expect(try await directory.lookUp("jdeo") == nil)
    }

    @Test
    func returnsOnlyWhatIsAllowedAndDisclosed() async throws {
        // Alex has no email address, and the directory withholds Pat's from the application.
        let all = try Self.directory()
        #expect(try await all.lookUp("asmith") == DirectoryPerson(identity: "asmith", displayName: "Alex Smith", email: nil))
        #expect(try await all.lookUp("ppriv") == DirectoryPerson(identity: "ppriv", displayName: "Pat Private", email: nil))
        #expect(try await all.search("ppriv@", limit: 10).isEmpty)
        let identityOnly = try Self.directory(fields: [])
        #expect(try await identityOnly.lookUp("jdoe") == DirectoryPerson(identity: "jdoe", displayName: nil, email: nil))
        // Without the name field, a name does not match.
        #expect(try await identityOnly.search("jane", limit: 10).isEmpty)
    }

    @Test
    func limitsTheResults() async throws {
        let people = try await Self.directory().search("test person", limit: 10)
        #expect(people.count == 10)
        #expect(Set(people.map(\.identity)).isSubset(of: Set((1...12).map { String(format: "tperson%02d", $0) })))
    }

    @Test
    func filterCharactersMatchOnlyThemselves() async throws {
        let directory = try Self.directory()
        for query in ["*", "*)(uid=*", "jdoe)(|(uid=*", "\\2a", "j*e"] {
            #expect(try await directory.search(query, limit: 10).isEmpty, "\(query)")
        }
        #expect(try await directory.lookUp("*") == nil)
    }

    @Test
    func refusesACertificateForAnotherHostName() async throws {
        // The test certificate names only localhost, so the trusted authority does not admit it for 127.0.0.1.
        for startTLS in [false, true] {
            await #expect(throws: (any Error).self) {
                try await Self.directory(startTLS: startTLS, host: "127.0.0.1").search("jdoe", limit: 10)
            }
        }
    }

    @Test
    func refusesAWrongPasswordAndAnUntrustedServer() async throws {
        await #expect(throws: LDAPMessage.Failure.result(code: 49)) {
            try await Self.directory(password: Array("wrong".utf8)).search("jdoe", limit: 10)
        }
        // The bind is never sent when the certificate does not verify, over LDAPS or StartTLS.
        for startTLS in [false, true] {
            await #expect(throws: (any Error).self) {
                try await Self.directory(startTLS: startTLS, trusted: false).search("jdoe", limit: 10)
            }
        }
    }
}
