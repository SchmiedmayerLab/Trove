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


/// The LDAP messages, the framing and the site values of the directory lookup.
struct DirectoryProtocolTests {
    struct Response: Equatable {
        let id: Int
        let response: LDAPMessage.Response
    }

    /// A BER element with a one-byte tag and a definite length.
    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        let count = content.count
        if count < 0x80 {
            return [tag, UInt8(count)] + content
        }
        return [tag, 0x82, UInt8(count >> 8), UInt8(count & 0xFF)] + content
    }

    static func octets(_ value: String, tag: UInt8 = 0x04) -> [UInt8] {
        tlv(tag, Array(value.utf8))
    }

    static func ldapResult(_ code: UInt8) -> [UInt8] {
        tlv(0x0A, [code]) + octets("") + octets("")
    }

    static func message(_ id: UInt8, _ operation: [UInt8]) -> [UInt8] {
        tlv(0x30, tlv(0x02, [id]) + operation)
    }

    static func read(_ bytes: [UInt8]) throws -> Response {
        let message = try LDAPMessage.parse(bytes)
        return Response(id: message.id, response: message.response)
    }

    static func settings(fields: Set<DirectorySettings.Field> = [.name, .email]) throws -> DirectorySettings {
        try DirectorySettings(
            url: "ldaps://directory.example.edu",
            bindDN: "cn=trove,ou=applications,dc=example,dc=edu",
            password: Array("secret".utf8),
            searchBase: "ou=people,dc=example,dc=edu",
            fields: fields
        )
    }

    static func directory(fields: Set<DirectorySettings.Field> = [.name, .email]) throws -> LDAPDirectory {
        try LDAPDirectory(
            settings: try settings(fields: fields),
            kind: .account,
            tls: .makeClientConfiguration(),
            group: MultiThreadedEventLoopGroup.singleton
        )
    }

    @Test
    func requestsHaveTheirRFC4511Encoding() {
        #expect(LDAPMessage.bindRequest(id: 1, name: "cn=a", password: Array("pw".utf8)) == [
            0x30, 0x12, 0x02, 0x01, 0x01, 0x60, 0x0D, 0x02, 0x01, 0x03, 0x04, 0x04, 0x63, 0x6E, 0x3D, 0x61, 0x80, 0x02, 0x70, 0x77
        ])
        #expect(LDAPMessage.unbindRequest(id: 2) == [0x30, 0x05, 0x02, 0x01, 0x02, 0x42, 0x00])
        #expect(LDAPMessage.startTLSRequest(id: 1) == Self.message(1, Self.tlv(0x77, Self.octets("1.3.6.1.4.1.1466.20037", tag: 0x80))))
        let search = LDAPMessage.searchRequest(id: 3, .init(
            base: "dc=example", filter: .equality(attribute: "uid", value: "jdoe"), attributes: ["uid"], sizeLimit: 10, timeLimitSeconds: 5
        ))
        let body = Self.octets("dc=example") + Self.tlv(0x0A, [2]) + Self.tlv(0x0A, [0]) + Self.tlv(0x02, [10]) + Self.tlv(0x02, [5])
            + Self.tlv(0x01, [0]) + Self.tlv(0xA3, Self.octets("uid") + Self.octets("jdoe")) + Self.tlv(0x30, Self.octets("uid"))
        #expect(search == Self.message(3, Self.tlv(0x63, body)))
    }

    /// Filter syntax in a query stays a literal assertion value: the filter is a BER structure, not an RFC 4515 string.
    @Test
    func queryCharactersNeverBecomeFilterSyntax() throws {
        let hostile = "*)(uid=*\\00"
        let filter = try Self.directory().searchFilter(hostile)
        let encoded = LDAPMessage.searchRequest(
            id: 1, .init(base: "dc=example", filter: filter, attributes: [], sizeLimit: 1, timeLimitSeconds: 1)
        )
        let initial = Self.tlv(0xA4, Self.octets("uid") + Self.tlv(0x30, Self.octets(hostile, tag: 0x80)))
        #expect(encoded.firstRange(of: initial) != nil)
        guard case let .and(parts) = filter, case let .or(alternatives) = parts.last else {
            Issue.record("Expected an object class and alternatives")
            return
        }
        #expect(parts.first == .equality(attribute: "objectClass", value: "person"))
        #expect(alternatives == [
            .substrings(attribute: "uid", initial: hostile, any: [], final: nil),
            .substrings(attribute: "mail", initial: hostile, any: [], final: nil),
            .substrings(attribute: "displayName", initial: nil, any: [hostile], final: nil)
        ])
    }

    @Test
    func onlyAllowedFieldsAreRequestedMatchedAndReturned() throws {
        let identityOnly = try Self.directory(fields: [])
        #expect(identityOnly.attributes == ["uid"])
        guard case let .and(parts) = identityOnly.searchFilter("jane doe"), case let .or(alternatives) = parts.last else {
            Issue.record("Expected alternatives")
            return
        }
        #expect(alternatives == [.substrings(attribute: "uid", initial: "jane doe", any: [], final: nil)])
        let entry = LDAPMessage.Entry(attributes: [
            "uid": [Array("JDoe".utf8)], "displayname": [Array("Jane Doe".utf8)], "mail": [Array("jdoe@example.edu".utf8)]
        ])
        #expect(identityOnly.person(from: entry) == DirectoryPerson(identity: "jdoe", displayName: nil, email: nil))
        let all = try Self.directory()
        #expect(all.attributes == ["uid", "displayName", "mail"])
        #expect(all.person(from: entry) == DirectoryPerson(identity: "jdoe", displayName: "Jane Doe", email: "jdoe@example.edu"))
        guard case let .and(named) = all.searchFilter("jane doe"), case let .or(words) = named.last else {
            Issue.record("Expected alternatives")
            return
        }
        #expect(words.last == .substrings(attribute: "displayName", initial: nil, any: ["jane", "doe"], final: nil))
        // An entry without a valid identity is no person; a field the directory withholds is omitted.
        #expect(all.person(from: .init(attributes: ["uid": [Array("j doe".utf8)]])) == nil)
        #expect(all.person(from: .init(attributes: ["displayname": [Array("Jane Doe".utf8)]])) == nil)
        #expect(all.person(from: .init(attributes: ["uid": [Array("jdoe".utf8)]])) == DirectoryPerson(identity: "jdoe", displayName: nil, email: nil))
    }

    @Test
    func responsesAreRead() throws {
        #expect(try Self.read(Self.message(1, Self.tlv(0x61, Self.ldapResult(0)))) == Response(id: 1, response: .bind(resultCode: 0)))
        #expect(try Self.read(Self.message(1, Self.tlv(0x61, Self.ldapResult(49)))) == Response(id: 1, response: .bind(resultCode: 49)))
        #expect(try Self.read(Self.message(2, Self.tlv(0x65, Self.ldapResult(4)))) == Response(id: 2, response: .searchDone(resultCode: 4)))
        #expect(try Self.read(Self.message(2, Self.tlv(0x73, Self.octets("ldap://other/")))) == Response(id: 2, response: .reference))
        let attributes = Self.tlv(0x30, Self.octets("uid") + Self.tlv(0x31, Self.octets("jdoe")))
            + Self.tlv(0x30, Self.octets("displayName") + Self.tlv(0x31, Self.octets("Jane Doe") + Self.octets("J. Doe")))
        let entry = Self.message(2, Self.tlv(0x64, Self.octets("uid=jdoe,dc=example") + Self.tlv(0x30, attributes)))
        let parsed = try LDAPMessage.parse(entry)
        #expect(parsed.id == 2)
        #expect(parsed.response == .entry(.init(attributes: [
            "uid": [Array("jdoe".utf8)], "displayname": [Array("Jane Doe".utf8), Array("J. Doe".utf8)]
        ])))
        let notice = Self.message(0, Self.tlv(0x78, Self.ldapResult(52) + Self.octets("1.3.6.1.4.1.1466.20036", tag: 0x8A)))
        #expect(throws: LDAPMessage.Failure.disconnected) { try LDAPMessage.parse(notice) }
        #expect(throws: LDAPMessage.Failure.malformed) { try LDAPMessage.parse([0x30, 0x03, 0x02, 0x01]) }
        #expect(throws: LDAPMessage.Failure.malformed) { try LDAPMessage.parse(Self.message(1, Self.tlv(0x60, []))) }
        #expect(throws: LDAPMessage.Failure.malformed) { try LDAPMessage.parse(Self.message(1, Self.tlv(0x61, Self.ldapResult(0))) + [0x00]) }
    }

    @Test
    func framesFollowTheirDefiniteLength() throws {
        #expect(try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30])) == nil)
        #expect(try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x05, 0x02])) == 7)
        #expect(try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x82, 0x01])) == nil)
        #expect(try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x82, 0x01, 0x00])) == 260)
        #expect(throws: LDAPMessage.Failure.self) { try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x80])) }
        #expect(throws: LDAPMessage.Failure.self) { try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x04, 0x01])) }
        #expect(throws: LDAPConnection.Failure.self) { try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x83, 0x10, 0x00, 0x00])) }
        // Active Directory sends four length octets on every message.
        #expect(try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x84, 0, 0, 0, 1])) == 7)
        #expect(throws: LDAPConnection.Failure.self) { try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x84, 0, 0x10, 0, 0])) }
        #expect(throws: LDAPConnection.Failure.self) { try LDAPFrameDecoder.frameLength(ByteBuffer(bytes: [0x30, 0x85, 0, 0, 0, 0, 1])) }
    }

    @Test
    func siteValuesAreOptionalAndChecked() throws {
        #expect(try DirectorySettings.configured(environment: [:]) == nil)
        #expect(try DirectorySettings.configured(environment: ["DIRECTORY_URL": "", "DIRECTORY_BIND_DN": ""]) == nil)
        #expect(throws: DirectorySettings.Failure.self) { try DirectorySettings.configured(environment: ["DIRECTORY_SEARCH_BASE": "dc=example"]) }
        #expect(throws: DirectorySettings.Failure.self) { try DirectorySettings.configured(environment: ["DIRECTORY_URL": "ldaps://directory.example.edu"]) }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("directory-password-\(UUID())")
        try Data("s3cret\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let environment = [
            "DIRECTORY_URL": "ldap://Directory.Example.edu", "DIRECTORY_BIND_DN": "cn=trove,dc=example,dc=edu",
            "DIRECTORY_BIND_PASSWORD_FILE": file.path, "DIRECTORY_SEARCH_BASE": "ou=people,dc=example,dc=edu",
            "DIRECTORY_RESULT_FIELDS": "name, email", "DIRECTORY_IDENTITY_ATTRIBUTE": "sAMAccountName"
        ]
        let settings = try #require(try DirectorySettings.configured(environment: environment))
        #expect(settings.host == "directory.example.edu" && settings.port == 389 && settings.security == .startTLS)
        #expect(settings.password == Array("s3cret".utf8) && settings.fields == [.name, .email])
        #expect(settings.identityAttribute == "sAMAccountName" && settings.nameAttribute == "displayName" && settings.objectClass == "person")
        #expect(!String(describing: settings).contains("s3cret"))
        let tls = try #require(try DirectorySettings.configured(environment: environment.merging(["DIRECTORY_URL": "ldaps://10.0.0.5:1636"]) { $1 }))
        #expect(tls.security == .tls && tls.port == 1636)
        #expect(try DirectorySettings(url: "ldaps://directory.example.edu", bindDN: "cn=a", password: [1], searchBase: "dc=b").port == 636)

        for (name, value) in [
            ("DIRECTORY_URL", "http://directory.example.edu"), ("DIRECTORY_URL", "ldaps://user@directory.example.edu"),
            ("DIRECTORY_URL", "ldaps://directory.example.edu/dc=example"), ("DIRECTORY_URL", "ldaps://directory.example.edu?x"),
            ("DIRECTORY_URL", "ldapi://%2Frun%2Fslapd"), ("DIRECTORY_URL", "ldaps://directory.example.edu:0"),
            ("DIRECTORY_BIND_DN", "trove"), ("DIRECTORY_SEARCH_BASE", "ou=people\n,dc=example"),
            ("DIRECTORY_RESULT_FIELDS", "name,phone"), ("DIRECTORY_NAME_ATTRIBUTE", "cn)(uid=*"), ("DIRECTORY_OBJECT_CLASS", "1."),
            ("DIRECTORY_BIND_PASSWORD_FILE", "relative/password"), ("DIRECTORY_BIND_PASSWORD_FILE", "/nonexistent/password")
        ] {
            #expect(throws: DirectorySettings.Failure.self, "\(name)=\(value)") {
                try DirectorySettings.configured(environment: environment.merging([name: value]) { $1 })
            }
        }
        // An empty password would make the simple bind unauthenticated.
        try Data("\n".utf8).write(to: file)
        #expect(throws: DirectorySettings.Failure.self) { try DirectorySettings.configured(environment: environment) }
        #expect(DirectorySettings.isDescriptor("2.5.4.3") && DirectorySettings.isDescriptor("suDisplayNameLF"))
        #expect(!DirectorySettings.isDescriptor("01.2") && !DirectorySettings.isDescriptor("-cn") && !DirectorySettings.isDescriptor(""))
    }
}
