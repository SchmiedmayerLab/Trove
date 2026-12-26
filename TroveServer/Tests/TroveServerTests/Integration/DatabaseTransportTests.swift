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
        private let received: NIOLockedValueBox<[UInt8]>
        private var answeredTLSRequest = false

        init(tls: NIOSSLContext?, received: NIOLockedValueBox<[UInt8]>) {
            self.tls = tls
            self.received = received
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Array(unwrapInboundIn(data).readableBytesView)
            guard !answeredTLSRequest, bytes == Self.tlsRequest else {
                received.withLockedValue { $0 += bytes }
                context.writeAndFlush(wrapOutboundOut(Self.refusal), promise: nil)
                context.close(promise: nil)
                return
            }
            answeredTLSRequest = true
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: tls == nil ? "N" : "S")), promise: nil)
            guard let tls else {
                return
            }
            do {
                try context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .first)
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
            let received = try await startupMessage(at: endpoint)
            if endpoint == .trusted {
                try #require(received.firstRange(of: Array(username.utf8)) != nil, "The trusted control received no startup message")
            } else {
                try #require(received.isEmpty, "\(endpoint.rawValue) received data")
            }
        }
    }

    /// Opens a connection with the production configuration and returns what the server received inside TLS, or after
    /// it declined TLS.
    private static func startupMessage(at endpoint: Endpoint) async throws -> [UInt8] {
        let certificates = try TransportCertificates(
            hostname: endpoint == .wrongHostName ? "wrong.example.test" : "localhost", expired: endpoint == .expired
        )
        let tls = try endpoint == .plaintext ? nil : NIOSSLContext(configuration: certificates.server)
        let received = NIOLockedValueBox<[UInt8]>([])
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(PostgresServer(tls: tls, received: received))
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
        return received.withLockedValue { $0 }
    }

    @Test
    func databaseClientSendsItsLoginOnlyToAVerifiedServer() async throws {
        // The database settings come from the process environment. The child owns those mutations.
        try await #require(processExitsWith: .success) {
            try await DatabaseTransportTests.checkEveryEndpoint()
        }
    }
}
