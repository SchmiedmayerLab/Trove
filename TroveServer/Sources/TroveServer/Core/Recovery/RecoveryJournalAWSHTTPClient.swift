//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOHTTP1
import SotoS3


#if os(Linux)
import FoundationXML


#endif


/// A missing key must have an ordinary S3 error envelope with one exact NoSuchKey code.
/// Inspect the original bounded XML before Soto can collapse duplicate fields or normalize error codes.
private final class JournalMissingKeyEnvelope: NSObject, XMLParserDelegate {
    private static let allowedFields: Set<String> = ["Code", "Message", "Key", "Resource", "BucketName", "RequestId", "HostId"]
    private var depth = 0
    private var fields: [String: String] = [:]
    private var value = ""
    private var invalid = false

    static func validate(_ body: ByteBuffer, bucket: String, key: String, headers: HTTPHeaders) throws {
        let data = Data(body.readableBytesView)
        guard let xml = String(data: data, encoding: .utf8), !xml.utf8.contains(0),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw RecoveryJournalError.storageUnavailable }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.externalEntityResolvingPolicy = .never
        let envelope = Self()
        parser.delegate = envelope
        guard parser.parse(), parser.parserError == nil, !envelope.invalid, envelope.depth == 0,
              envelope.fields["Code"]?.utf8.elementsEqual("NoSuchKey".utf8) == true,
              envelope.fields["Message"] != nil, envelope.fields["RequestId"] != nil,
              envelope.fields["Key"] != nil || envelope.fields["Resource"] != nil,
              envelope.matches("Key", key), envelope.matches("BucketName", bucket),
              envelope.matches("Resource", "/\(bucket)/\(key)"),
              envelope.matchesID("RequestId", headers["x-amz-request-id"]),
              envelope.matchesID("HostId", headers["x-amz-id-2"]) else {
            throw RecoveryJournalError.storageUnavailable
        }
    }

    private func matches(_ field: String, _ expected: String) -> Bool {
        fields[field]?.utf8.elementsEqual(expected.utf8) ?? true
    }

    private func matchesID(_ field: String, _ headers: [String]) -> Bool {
        guard let identifier = fields[field] else {
            return true
        }
        return identifier.utf8.allSatisfy { (33...126).contains($0) }
            && (headers.isEmpty || (headers.count == 1 && headers[0].utf8.elementsEqual(identifier.utf8)))
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes attributeDict: [String: String]
    ) {
        depth += 1
        switch depth {
        case 1:
            guard elementName == "Error", attributeDict.isEmpty || attributeDict == ["xmlns": "http://s3.amazonaws.com/doc/2006-03-01/"] else {
                reject(parser)
                return
            }
        case 2:
            guard elementName.utf8.allSatisfy({ $0 < 128 }), Self.allowedFields.contains(elementName),
                  attributeDict.isEmpty, fields[elementName] == nil else {
                reject(parser)
                return
            }
            value = ""
        default:
            reject(parser)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if depth == 2 {
            value += string
        } else if depth == 1 && !string.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains) {
            reject(parser)
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        reject(parser)
    }

    func parser(_ parser: XMLParser, foundComment comment: String) {
        if depth == 2 {
            reject(parser)
        }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        if depth == 2 {
            reject(parser)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2 {
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                reject(parser)
                return
            }
            fields[elementName] = value
        }
        depth -= 1
    }

    private func reject(_ parser: XMLParser) {
        invalid = true
        parser.abortParsing()
    }
}


/// Soto collates nonstreaming responses and errors before decoding them. Enforce the size limit at its HTTP boundary.
struct RecoveryJournalAWSHTTPClient: AWSHTTPClient {
    static let maximumPageBytes = 2 * 1024 * 1024
    static let maximumControlResponseBytes = 64 * 1024

    let transport: any AWSHTTPClient
    let configuration: S3RecoveryJournalConfiguration

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let target = try validateRequest(request)
        do {
            let response = try await transport.execute(request: request, timeout: timeout, logger: AWSClient.loggingDisabled)
            guard !(200...299).contains(response.status.code) || response.status == .ok else {
                throw RecoveryJournalError.storageUnavailable
            }
            let limit = response.status == .ok ? target.limit : Self.maximumControlResponseBytes
            let lengths = response.headers["content-length"]
            guard lengths.isEmpty || (lengths.count == 1 && lengths.first.flatMap(Int.init).map({ (0...limit).contains($0) }) == true),
                  (response.body.length ?? 0) <= limit else { throw RecoveryJournalError.storageUnavailable }
            let body = try await response.body.collect(upTo: limit)
            guard body.readableBytes <= limit,
                  lengths.isEmpty || lengths.first.flatMap(Int.init) == body.readableBytes else { throw RecoveryJournalError.storageUnavailable }
            if request.url.host == configuration.s3Host, response.status == .notFound {
                guard let key = target.getKey else { throw RecoveryJournalError.storageUnavailable }
                try JournalMissingKeyEnvelope.validate(body, bucket: configuration.bucket, key: key, headers: response.headers)
            }
            return .init(status: response.status, headers: response.headers, body: .init(buffer: body))
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
    }

    private func validateRequest(_ request: AWSHTTPRequest) throws -> (limit: Int, getKey: String?) {
        let url = request.url
        guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil, url.fragment == nil else {
            throw RecoveryJournalError.wrongBinding
        }
        if url.host == configuration.stsHost, request.method == .POST, url.path == "/", url.query == nil {
            return (Self.maximumControlResponseBytes, nil)
        }
        guard url.host == configuration.s3Host, request.headers["x-amz-expected-bucket-owner"] == [configuration.expectedOwner],
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false), let items = components.queryItems else {
            throw RecoveryJournalError.wrongBinding
        }
        let path = components.percentEncodedPath
        if request.method == .GET, path.isEmpty || path == "/" {
            let names = items.map(\.name)
            guard items.filter({ $0.name == "list-type" }).map(\.value) == ["2"],
                  items.filter({ $0.name == "prefix" }).map(\.value) == [configuration.binding.prefix],
                  let maxKeys = items.first(where: { $0.name == "max-keys" })?.value.flatMap(Int.init), (1...1_000).contains(maxKeys),
                  Set(names).count == names.count, Set(names).isSubset(of: ["list-type", "prefix", "max-keys", "continuation-token"]) else {
                throw RecoveryJournalError.wrongBinding
            }
            return (Self.maximumPageBytes, nil)
        }
        // Decode the wire path once, preserving trailing slashes. Journal keys need no escaping in S3's /bucket/key resource.
        guard path.hasPrefix("/"), let key = String(path.dropFirst()).removingPercentEncoding,
              RecoveryJournalRecordKey(key: key, prefix: configuration.binding.prefix) != nil else {
            throw RecoveryJournalError.wrongBinding
        }
        switch request.method {
        case .GET where items == [.init(name: "x-id", value: "GetObject")]: return (RecoveryJournalEncoding.maximumBytes, key)
        case .PUT where items == [.init(name: "x-id", value: "PutObject")] && request.headers["if-none-match"] == ["*"]:
            return (Self.maximumControlResponseBytes, nil)
        default: throw RecoveryJournalError.wrongBinding
        }
    }
}
