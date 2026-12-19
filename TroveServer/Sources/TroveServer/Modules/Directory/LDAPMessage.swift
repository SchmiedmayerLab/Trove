//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SwiftASN1


/// The LDAPv3 messages of RFC 4511 that the directory lookup sends and reads: simple bind, StartTLS, search and unbind.
///
/// Filters are BER structures, so a value is always an assertion value and never filter syntax; the string escaping
/// of RFC 4515 applies to the string form, which the lookup never parses or builds.
enum LDAPMessage {
    enum Failure: Error, Equatable {
        case malformed
        /// The server answered with another result code than success.
        case result(code: Int)
        /// The server ended the session with a notice of disconnection.
        case disconnected
    }

    /// A search filter (RFC 4511, section 4.5.1.7).
    indirect enum Filter: Equatable, Sendable {
        case and([Filter])
        case or([Filter])
        case equality(attribute: String, value: String)
        /// A substring match: an optional initial part, parts in between, and an optional final part.
        case substrings(attribute: String, initial: String?, any: [String], final: String?)
    }

    /// A search result entry with the attribute values the server returned, keyed by lowercase attribute description.
    struct Entry: Equatable, Sendable {
        let attributes: [String: [[UInt8]]]
    }

    /// The parameters of a search request.
    struct Search: Sendable {
        let base: String
        let filter: Filter
        let attributes: [String]
        let sizeLimit: Int
        let timeLimitSeconds: Int
    }

    enum Response: Equatable, Sendable {
        case bind(resultCode: Int)
        case extended(resultCode: Int)
        case entry(Entry)
        /// A continuation reference; the lookup does not follow referrals.
        case reference
        case searchDone(resultCode: Int)
    }

    static let startTLSName = "1.3.6.1.4.1.1466.20037"
    static let noticeOfDisconnectionName = "1.3.6.1.4.1.1466.20036"

    static let success = 0
    static let sizeLimitExceeded = 4

    // MARK: Requests

    static func bindRequest(id: Int, name: String, password: [UInt8]) -> [UInt8] {
        message(id: id) { coder in
            coder.appendConstructedNode(identifier: application(0)) { coder in
                appendInteger(3, to: &coder)
                appendOctets(Array(name.utf8), to: &coder)
                appendOctets(password, to: &coder, identifier: context(0))
            }
        }
    }

    static func startTLSRequest(id: Int) -> [UInt8] {
        message(id: id) { coder in
            coder.appendConstructedNode(identifier: application(23)) { coder in
                appendOctets(Array(startTLSName.utf8), to: &coder, identifier: context(0))
            }
        }
    }

    /// A search of the whole subtree below the base that never dereferences aliases and returns the named attributes.
    static func searchRequest(id: Int, _ search: Search) -> [UInt8] {
        message(id: id) { coder in
            coder.appendConstructedNode(identifier: application(3)) { coder in
                appendOctets(Array(search.base.utf8), to: &coder)
                appendInteger(2, to: &coder, identifier: .enumerated)
                appendInteger(0, to: &coder, identifier: .enumerated)
                appendInteger(search.sizeLimit, to: &coder)
                appendInteger(search.timeLimitSeconds, to: &coder)
                coder.appendPrimitiveNode(identifier: .boolean) { $0.append(0x00) }
                append(search.filter, to: &coder)
                coder.appendConstructedNode(identifier: .sequence) { coder in
                    for attribute in search.attributes {
                        appendOctets(Array(attribute.utf8), to: &coder)
                    }
                }
            }
        }
    }

    static func unbindRequest(id: Int) -> [UInt8] {
        message(id: id) { coder in
            coder.appendPrimitiveNode(identifier: application(2)) { _ in }
        }
    }

    // MARK: Responses

    /// Reads one complete LDAPMessage. Throws for anything outside the responses above, and for a notice of
    /// disconnection.
    static func parse(_ bytes: [UInt8]) throws -> (id: Int, response: Response) {
        let root: ASN1Node
        do {
            root = try BER.parse(bytes)
        } catch {
            throw Failure.malformed
        }
        guard root.identifier == .sequence, case .constructed(let parts) = root.content else {
            throw Failure.malformed
        }
        var elements = parts.makeIterator()
        guard let idNode = elements.next(), let id = try? Int(berEncoded: idNode, withIdentifier: .integer), id >= 0,
              let operation = elements.next() else {
            throw Failure.malformed
        }
        // Controls may follow; the lookup requests none and ignores any.
        return (id, try response(operation, id: id))
    }

    // MARK: Encoding


    private static func response(_ operation: ASN1Node, id: Int) throws -> Response {
        guard operation.identifier.tagClass == .application else {
            throw Failure.malformed
        }
        switch operation.identifier.tagNumber {
        case 1:
            return .bind(resultCode: try resultCode(of: operation))
        case 4:
            return .entry(try entry(operation))
        case 5:
            return .searchDone(resultCode: try resultCode(of: operation))
        case 19:
            return .reference
        case 24:
            let code = try resultCode(of: operation)
            if id == 0 || responseName(of: operation) == noticeOfDisconnectionName {
                throw Failure.disconnected
            }
            return .extended(resultCode: code)
        default:
            throw Failure.malformed
        }
    }

    private static func message(id: Int, _ operation: (inout DER.Serializer) -> Void) -> [UInt8] {
        var coder = DER.Serializer()
        coder.appendConstructedNode(identifier: .sequence) { coder in
            appendInteger(id, to: &coder)
            operation(&coder)
        }
        return coder.serializedBytes
    }

    private static func append(_ filter: Filter, to coder: inout DER.Serializer) {
        switch filter {
        case .and(let filters):
            coder.appendConstructedNode(identifier: context(0)) { coder in
                for filter in filters {
                    append(filter, to: &coder)
                }
            }
        case .or(let filters):
            coder.appendConstructedNode(identifier: context(1)) { coder in
                for filter in filters {
                    append(filter, to: &coder)
                }
            }
        case let .equality(attribute, value):
            coder.appendConstructedNode(identifier: context(3)) { coder in
                appendOctets(Array(attribute.utf8), to: &coder)
                appendOctets(Array(value.utf8), to: &coder)
            }
        case let .substrings(attribute, initial, any, final):
            coder.appendConstructedNode(identifier: context(4)) { coder in
                appendOctets(Array(attribute.utf8), to: &coder)
                coder.appendConstructedNode(identifier: .sequence) { coder in
                    if let initial {
                        appendOctets(Array(initial.utf8), to: &coder, identifier: context(0))
                    }
                    for part in any {
                        appendOctets(Array(part.utf8), to: &coder, identifier: context(1))
                    }
                    if let final {
                        appendOctets(Array(final.utf8), to: &coder, identifier: context(2))
                    }
                }
            }
        }
    }

    private static func appendInteger(_ value: Int, to coder: inout DER.Serializer, identifier: ASN1Identifier = .integer) {
        // Serializing a fixed-width integer cannot fail.
        try? value.serialize(into: &coder, withIdentifier: identifier)
    }

    private static func appendOctets(_ bytes: [UInt8], to coder: inout DER.Serializer, identifier: ASN1Identifier = .octetString) {
        coder.appendPrimitiveNode(identifier: identifier) { $0.append(contentsOf: bytes) }
    }

    private static func application(_ number: UInt) -> ASN1Identifier {
        ASN1Identifier(tagWithNumber: number, tagClass: .application)
    }

    private static func context(_ number: UInt) -> ASN1Identifier {
        ASN1Identifier(tagWithNumber: number, tagClass: .contextSpecific)
    }

    // MARK: Decoding

    private static func children(of node: ASN1Node) throws -> ASN1NodeCollection {
        guard case .constructed(let children) = node.content else { throw Failure.malformed }
        return children
    }

    /// The result code of an LDAPResult, whose first component is the ENUMERATED result code.
    private static func resultCode(of node: ASN1Node) throws -> Int {
        var elements = try children(of: node).makeIterator()
        guard let code = elements.next(), let value = try? Int(berEncoded: code, withIdentifier: .enumerated), value >= 0 else {
            throw Failure.malformed
        }
        return value
    }

    /// The responseName [10] of an ExtendedResponse, or nil without one.
    private static func responseName(of node: ASN1Node) -> String? {
        guard let children = try? children(of: node) else {
            return nil
        }
        let name = ASN1Identifier(tagWithNumber: 10, tagClass: .contextSpecific)
        return children.first { $0.identifier == name }
            .flatMap { try? ASN1OctetString(berEncoded: $0, withIdentifier: name) }
            .map { String(decoding: $0.bytes, as: UTF8.self) }
    }

    private static func octets(_ node: ASN1Node) throws -> [UInt8] {
        do {
            return Array(try ASN1OctetString(berEncoded: node, withIdentifier: .octetString).bytes)
        } catch {
            throw Failure.malformed
        }
    }

    private static func entry(_ node: ASN1Node) throws -> Entry {
        var elements = try children(of: node).makeIterator()
        guard let name = elements.next(), let list = elements.next() else { throw Failure.malformed }
        _ = try octets(name)
        guard list.identifier == .sequence else { throw Failure.malformed }
        var attributes: [String: [[UInt8]]] = [:]
        for attribute in try children(of: list) {
            guard attribute.identifier == .sequence else { throw Failure.malformed }
            var parts = try children(of: attribute).makeIterator()
            guard let type = parts.next(), let values = parts.next(), values.identifier == .set else { throw Failure.malformed }
            let description = String(decoding: try octets(type), as: UTF8.self).lowercased()
            attributes[description, default: []] += try children(of: values).map(octets)
        }
        return Entry(attributes: attributes)
    }
}
