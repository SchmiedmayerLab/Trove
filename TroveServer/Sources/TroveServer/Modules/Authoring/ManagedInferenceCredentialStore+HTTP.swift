// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import Vapor


private struct SecretHTTPClientLifecycle: LifecycleHandler {
    let client: HTTPClient

    func shutdownAsync(_ app: Application) async {
        do {
            try await client.shutdown()
        } catch {
            app.logger.error("Inference credential client shutdown failed")
        }
    }
}


extension ManagedInferenceCredentialStore {
    private struct WorkloadToken: Decodable {
        enum CodingKeys: String, CodingKey {
            case token = "access_token"
            case expiresIn = "expires_in"
            case tokenType = "token_type"
        }

        let token: String
        let expiresIn: Int
        let tokenType: String
    }

    init(
        resource: Resource,
        encryption: CredentialEncryption,
        application: Application,
        workloadToken: @escaping @Sendable () async throws -> String
    ) throws {
        let client = try Self.client(for: application)
        self.init(resource: resource, encryption: encryption, prepareTransport: Self.transport(client: client, workloadToken: workloadToken))
    }

    /// Use one HTTP client for both metadata and versioned secret requests.
    static func gkeTransport(application: Application) throws -> PrepareTransport {
        let client = try client(for: application)
        return transport(client: client) {
            try await Self.gkeWorkloadToken(on: client)
        }
    }

    private static func client(for application: Application) throws -> HTTPClient {
        let policy = try application.outboundTransport
        var configuration = HTTPClient.Configuration(
            tlsConfiguration: policy.tls, redirectConfiguration: .disallow, timeout: .init(read: .seconds(10))
        )
        configuration.connectionPool.retryConnectionEstablishment = false
        configuration.tracing.tracer = nil
        let client = HTTPClient(
            eventLoopGroup: application.eventLoopGroup, configuration: configuration
        )
        application.lifecycle.use(SecretHTTPClientLifecycle(client: client))
        return client
    }

    private static func gkeWorkloadToken(on client: HTTPClient) async throws -> String {
        let destination = "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token"
        var request = HTTPClientRequest(url: destination)
        request.headers = ["Metadata-Flavor": "Google", "Accept": "application/json"]
        do {
            let deadline = NIODeadline.now() + .seconds(5)
            let response = try await client.execute(request, deadline: deadline)
            guard response.status == .ok, response.headers.first(name: "Metadata-Flavor") == "Google" else {
                throw Failure.unavailable
            }
            let bytes = try await Self.collect(response.body, deadline: deadline)
            return try decodeWorkloadToken(bytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unavailable
        }
    }

    static func decodeWorkloadToken(_ bytes: Data) throws -> String {
        guard (1...16_384).contains(bytes.count),
              let response = try? JSONDecoder().decode(WorkloadToken.self, from: bytes),
              response.expiresIn > 0, response.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame,
              isValidWorkloadToken(response.token) else { throw Failure.unavailable }
        return response.token
    }

    private static func isValidWorkloadToken(_ token: String) -> Bool {
        (1...16_384).contains(token.utf8.count) && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func transport(
        client: HTTPClient, workloadToken: @escaping @Sendable () async throws -> String
    ) -> PrepareTransport {
        { method, destination, body in
            let token: String
            do {
                token = try await workloadToken()
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure.unavailable
            }
            guard isValidWorkloadToken(token) else {
                throw Failure.unavailable
            }
            var headers: HTTPHeaders = ["Accept": "application/json", "Authorization": "Bearer " + token]
            if body != nil {
                headers.add(name: "Content-Type", value: "application/json")
            }
            let request = try HTTPClient.Request(
                url: destination.absoluteString,
                method: method == .get ? .GET : .POST,
                headers: headers,
                body: body.map { .byteBuffer(ByteBuffer(data: $0)) }
            )
            let start = submission(for: request, client: client)
            return method == .get ? .read(start) : .write(start)
        }
    }

    private static func submission(for request: HTTPClient.Request, client: HTTPClient) -> Start {
        {
            let deadline = NIODeadline.now() + .seconds(10)
            let exchange = HostedAuthoringHTTPExchange.start(
                request: request, client: client, deadline: deadline, maximumResponseBytes: 16_384
            )
            return PendingResponse(response: {
                let response = try await exchange.response()
                guard response.status == .ok, NIODeadline.now() < deadline else { throw Failure.unavailable }
                return response.body.map { Data($0.readableBytesView) } ?? Data()
            }, cancel: { exchange.cancel() })
        }
    }

    private static func collect(_ body: HTTPClientResponse.Body, deadline: NIODeadline) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { tasks in
            tasks.addTask {
                Data(try await body.collect(upTo: 16_384).readableBytesView)
            }
            tasks.addTask {
                try await Task.sleep(for: .nanoseconds(max(0, (deadline - .now()).nanoseconds)))
                throw Failure.unavailable
            }
            defer { tasks.cancelAll() }
            guard let data = try await tasks.next() else { throw Failure.unavailable }
            try Task.checkCancellation()
            guard NIODeadline.now() < deadline else { throw Failure.unavailable }
            return data
        }
    }
}
