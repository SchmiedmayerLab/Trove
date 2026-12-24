// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


extension ManagedCredentialVault {
    typealias PrepareTransport = @Sendable (Method, URL, Data?) async throws -> Start<Data>

    enum Method: Sendable { case get, post }

    private struct Payload: Codable {
        let data: Data
    }

    private struct AddRequest: Encodable {
        let payload: Payload
    }

    private struct AddedVersion: Decodable {
        let name: String
        let state: String
    }

    private struct AccessedVersion: Decodable {
        let name: String
        let payload: Payload
    }

    private static let googleRoot = "https://secretmanager.googleapis.com/v1/"

    init(resource: Resource, encryption: CredentialEncryption, prepareTransport: @escaping PrepareTransport) {
        self.init(resource: resource, encryption: encryption) { bytes, _, arn in
            guard arn == nil, let destination = URL(string: Self.googleRoot + resource.name + ":addVersion") else {
                throw Failure.invalidConfiguration
            }
            let body = try JSONEncoder().encode(AddRequest(payload: .init(data: bytes)))
            let start = try await prepareTransport(.post, destination, body)
            return {
                let pending = try start()
                return .init(response: {
                    try Self.googleAddedReference(from: await pending.response(), resource: resource)
                }, cancel: pending.cancel)
            }
        } prepareRead: { reference in
            let name = resource.name + "/versions/\(reference.version)"
            guard reference.secretARN == nil, let version = Int64(reference.version), version > 0, String(version) == reference.version,
                  let destination = URL(string: Self.googleRoot + name + ":access") else { throw Failure.unavailable }
            let start = try await prepareTransport(.get, destination, nil)
            return {
                let pending = try start()
                return .init(response: {
                    let result = try JSONDecoder().decode(AccessedVersion.self, from: await pending.response())
                    guard result.name.utf8.elementsEqual(name.utf8) else { throw Failure.unavailable }
                    return result.payload.data
                }, cancel: pending.cancel)
            }
        }
    }

    private static func googleAddedReference(from bytes: Data, resource: Resource) throws -> Reference {
        let prefix = resource.name + "/versions/"
        guard let result = try? JSONDecoder().decode(AddedVersion.self, from: bytes),
              result.state == "ENABLED", result.name.hasPrefix(prefix),
              let version = Int64(result.name.dropFirst(prefix.count)), version > 0,
              result.name.utf8.elementsEqual((prefix + String(version)).utf8) else { throw Failure.writeUnconfirmed }
        return Reference(resource: resource.name, version: String(version))
    }
}
