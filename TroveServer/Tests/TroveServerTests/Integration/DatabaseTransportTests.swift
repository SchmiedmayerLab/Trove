//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// The PostgreSQL client of every server command, `migrate` of the operator Job included. The `psql` client of that Job
/// is covered by `test_database_operator_transport.py`.
struct DatabaseTransportTests {
    private enum Endpoint: String, CaseIterable {
        case trusted
        case plaintext
        case unknownAuthority
        case expired
        case wrongHostName
    }

    /// What a server observed of the client.
    private struct Observation {
        var requestedTLS = false
        var startedHandshake = false
        /// The bytes that arrived inside TLS, or after the server declined TLS.
        var received: [UInt8] = []
    }

    /// Records in front of the TLS handler that the client began the handshake.
    private final class HandshakeObserver: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer

        private static let handshakeRecord: UInt8 = 22

        private let observation: NIOLockedValueBox<Observation>

        init(observation: NIOLockedValueBox<Observation>) {
            self.observation = observation
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if unwrapInboundIn(data).readableBytesView.first == Self.handshakeRecord {
                observation.withLockedValue { $0.startedHandshake = true }
            }
            context.fireChannelRead(data)
        }
    }

    /// Answers the TLS request that opens a PostgreSQL connection, records what the client sends afterwards and refuses it.
    private final class PostgresServer: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private static let tlsRequest: [UInt8] = [0, 0, 0, 8, 4, 210, 22, 47]

        /// A fatal PostgreSQL error, which ends the client's attempt after its startup message.
        private static var refusal: ByteBuffer {
            let fields = Array("SFATAL\0VFATAL\0C28000\0MSynthetic refusal\0\0".utf8)
            var message = ByteBuffer(string: "E")
            message.writeInteger(Int32(fields.count + 4))
            message.writeBytes(fields)
            return message
        }

        private let tls: NIOSSLContext?
        private let observation: NIOLockedValueBox<Observation>
        private var answeredTLSRequest = false

        init(tls: NIOSSLContext?, observation: NIOLockedValueBox<Observation>) {
            self.tls = tls
            self.observation = observation
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Array(unwrapInboundIn(data).readableBytesView)
            guard !answeredTLSRequest, bytes == Self.tlsRequest else {
                observation.withLockedValue { $0.received += bytes }
                context.writeAndFlush(wrapOutboundOut(Self.refusal), promise: nil)
                context.close(promise: nil)
                return
            }
            answeredTLSRequest = true
            observation.withLockedValue { $0.requestedTLS = true }
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: tls == nil ? "N" : "S")), promise: nil)
            guard let tls else {
                return
            }
            do {
                try context.pipeline.syncOperations.addHandlers(
                    [HandshakeObserver(observation: observation), NIOSSLServerHandler(context: tls)], position: .first
                )
            } catch {
                context.fireErrorCaught(error)
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            // The client ends the handshake when it refuses the certificate.
            context.close(promise: nil)
        }
    }

    private static let username = "synthetic-transport-login"

    static func checkEveryEndpoint() async throws {
        for endpoint in Endpoint.allCases {
            let server = try await observeConnection(to: endpoint)
            // Without these, a client that never reached the server would pass as one that refused it.
            try #require(server.requestedTLS, "\(endpoint.rawValue) received no TLS request")
            try #require(server.startedHandshake == (endpoint != .plaintext), "\(endpoint.rawValue) saw an unexpected handshake state")
            if endpoint == .trusted {
                try #require(server.received.firstRange(of: Array(username.utf8)) != nil, "The trusted control received no startup message")
            } else {
                try #require(server.received.isEmpty, "\(endpoint.rawValue) received data")
            }
        }
    }

    /// Opens a connection with the production configuration and returns what the server observed.
    private static func observeConnection(to endpoint: Endpoint) async throws -> Observation {
        let certificates = try TransportCertificates(
            hostname: endpoint == .wrongHostName ? "wrong.example.test" : "localhost", expired: endpoint == .expired
        )
        let tls = try endpoint == .plaintext ? nil : NIOSSLContext(configuration: certificates.server)
        let observation = NIOLockedValueBox(Observation())
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(PostgresServer(tls: tls, observation: observation))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { server.close(promise: nil) }

        let port = try #require(server.localAddress?.port)
        let settings = [
            "DATABASE_HOST": "localhost", "DATABASE_PORT": String(port), "DATABASE_NAME": "synthetic",
            "DATABASE_USERNAME": username, "DATABASE_PASSWORD": "synthetic-password"
        ]
        for (name, value) in settings {
            try #require(setenv(name, value, 1) == 0)
        }

        let authority = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try certificates.authority.write(to: authority)
        defer { try? FileManager.default.removeItem(at: authority) }
        let app = try await Application.make(.testing)
        do {
            try OutboundTransportConfiguration(
                environment: .production, certificateAuthorityFile: endpoint == .unknownAuthority ? nil : authority.path
            ).configure(app)
            try DatabaseConfiguration.postgres.configure(for: app)
            let sql = try #require(app.db as? any SQLDatabase)
            // The trusted server refuses the login itself, so every attempt fails.
            try await #require(throws: (any Error).self) {
                try await sql.raw("SELECT 1").run()
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        return observation.withLockedValue { $0 }
    }

    @Test
    func databaseClientSendsItsLoginOnlyToAVerifiedServer() async throws {
        // The database settings come from the process environment. The child owns those mutations.
        try await #require(processExitsWith: .success) {
            try await DatabaseTransportTests.checkEveryEndpoint()
        }
    }
}
