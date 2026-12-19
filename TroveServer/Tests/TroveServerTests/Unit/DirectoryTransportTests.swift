//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
import Synchronization
import Testing
@testable import TroveServer


/// The session against a scripted loopback server: the bind never leaves without TLS, plaintext after the StartTLS
/// answer ends the session, and a silent server ends at the deadline.
struct DirectoryTransportTests {
    /// The bytes that the client sent.
    final class Recorder: Sendable {
        let bytes = Mutex<[UInt8]>([])
    }

    /// Answers the first bytes it receives with a fixed reply, unless it is empty, and records everything the client sends.
    final class ScriptedServer: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer

        let reply: [UInt8]
        let received: Recorder

        init(reply: [UInt8], received: Recorder) {
            self.reply = reply
            self.received = received
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
            let first = received.bytes.withLock { received in
                defer { received += bytes }
                return received.isEmpty
            }
            if first, !reply.isEmpty {
                context.writeAndFlush(NIOAny(ByteBuffer(bytes: reply)), promise: nil)
            }
        }
    }

    static let startTLSRequest = LDAPMessage.startTLSRequest(id: 1)
    static let startTLSSuccess = DirectoryProtocolTests.message(1, DirectoryProtocolTests.tlv(0x78, DirectoryProtocolTests.ldapResult(0)))

    static func directory(port: Int, startTLS: Bool) throws -> LDAPDirectory {
        let settings = try DirectorySettings(
            url: "\(startTLS ? "ldap" : "ldaps")://localhost:\(port)",
            bindDN: "cn=trove,dc=example",
            password: Array("synthetic-password".utf8),
            searchBase: "dc=example"
        )
        return try LDAPDirectory(settings: settings, kind: .account, tls: .makeClientConfiguration(), group: MultiThreadedEventLoopGroup.singleton)
    }

    /// Runs a search against a server that sends `reply` and returns what the client sent.
    static func exchange(reply: [UInt8], startTLS: Bool = true) async throws -> [UInt8] {
        let received = Recorder()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ScriptedServer(reply: reply, received: received))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { server.close(promise: nil) }
        let port = try #require(server.localAddress?.port)
        await #expect(throws: (any Error).self) {
            try await directory(port: port, startTLS: startTLS).search("jdoe", limit: 10)
        }
        return received.bytes.withLock { $0 }
    }

    @Test
    func aDeclinedStartTLSSendsNoBind() async throws {
        let declined = DirectoryProtocolTests.message(1, DirectoryProtocolTests.tlv(0x78, DirectoryProtocolTests.ldapResult(2)))
        #expect(try await Self.exchange(reply: declined) == Self.startTLSRequest)
        #expect(try await Self.exchange(reply: Array("not ldap".utf8)) == Self.startTLSRequest)
    }

    @Test
    func plaintextAfterTheStartTLSAnswerEndsTheSession() async throws {
        // A forged bind answer in the same plaintext write as the StartTLS answer is never read as part of the session.
        let forgedBind = DirectoryProtocolTests.message(2, DirectoryProtocolTests.tlv(0x61, DirectoryProtocolTests.ldapResult(0)))
        let received = try await Self.exchange(reply: Self.startTLSSuccess + forgedBind)
        #expect(received == Self.startTLSRequest)
    }

    @Test
    func theBindTravelsOnlyInsideTLS() async throws {
        // After a genuine StartTLS answer the client starts a TLS handshake, which the scripted server cannot complete.
        let received = try await Self.exchange(reply: Self.startTLSSuccess)
        #expect(Array(received.prefix(Self.startTLSRequest.count)) == Self.startTLSRequest)
        let rest = received.dropFirst(Self.startTLSRequest.count)
        // A TLS handshake record, and no plaintext bind or password.
        #expect(rest.first == 0x16)
        #expect(rest.firstRange(of: Array("synthetic-password".utf8)) == nil)
        #expect(rest.firstRange(of: Array("cn=trove,dc=example".utf8)) == nil)
    }

    @Test
    func aSessionReadsABoundedNumberOfMessages() async throws {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self, throwing: (any Error).self)
        let reference = DirectoryProtocolTests.message(9, DirectoryProtocolTests.tlv(0x73, DirectoryProtocolTests.octets("ldap://other/")))
        for _ in 0...LDAPConnection.maximumMessages {
            continuation.yield(reference)
        }
        let connection = LDAPConnection(channel: EmbeddedChannel(), responses: stream)
        await #expect(throws: LDAPMessage.Failure.malformed) { try await connection.response(to: 2) }
    }

    @Test
    func endsAtItsDeadlineWhenTheServerDoesNotAnswer() async throws {
        let started = ContinuousClock.now
        let received = try await Self.exchange(reply: [], startTLS: false)
        #expect(ContinuousClock.now - started < .seconds(7))
        // Over LDAPS the first bytes are the TLS handshake.
        #expect(received.first == 0x16)
    }
}
