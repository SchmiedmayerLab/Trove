// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import TroveAPIServer


enum DocumentExtraction: Sendable {
    case unsupported
    case extracted([Components.Schemas.AuthoringPassage], identity: String)
}


struct AuthoringExtractor: Sendable {
    typealias Operation = @Sendable (Data, Components.Schemas.AuthoringFormat) async throws -> DocumentExtraction

    /// The worker's private socket, shared with the server through the Compose volume.
    static let socket = "/run/trove-authoring/worker.sock"

    let run: Operation

    init(run: @escaping Operation) {
        self.run = run
    }

    init(client: HTTPClient, socket: String = Self.socket) {
        self.run = { source, format in try await Self.extract(source, format: format, client: client, socket: socket) }
    }

    private static func extract(
        _ source: Data, format: Components.Schemas.AuthoringFormat, client: HTTPClient, socket: String
    ) async throws -> DocumentExtraction {
        let unavailable = ServerError(status: .serviceUnavailable, title: "Extractor unavailable", detail: "Retry after the extraction lease expires")
        guard let host = socket.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw unavailable }
        var request = HTTPClientRequest(url: "http+unix://\(host)/" + format.rawValue)
        request.method = .POST
        request.body = .bytes(ByteBuffer(bytes: source))
        // This request has no outbound credential and its destination is a fixed local socket.
        do {
            let response = try await client.execute(request, timeout: .seconds(25))
            if response.status.code == 422 {
                return .unsupported
            }
            let identities = response.headers["Trove-Extractor-Identity"]
            guard response.status.code == 200, identities.count == 1, let identity = identities.first,
                  identity.wholeMatch(of: #/sha256:[0-9a-f]{64}/#) != nil else {
                throw unavailable
            }
            let bytes = try await response.body.collect(upTo: 256 * 1024)
            let passages = try JSONDecoder().decode([Components.Schemas.AuthoringPassage].self, from: Data(bytes.readableBytesView))
            guard (1...2048).contains(passages.count), passages.allSatisfy({ !$0.location.isEmpty && !$0.text.isEmpty }) else { throw unavailable }
            return .extracted(passages, identity: identity)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw unavailable
        }
    }
}
