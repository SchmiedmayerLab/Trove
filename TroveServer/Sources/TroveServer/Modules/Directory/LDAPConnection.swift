//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import NIOCore
import NIOPosix
import NIOSSL


/// Splits the byte stream into complete LDAPMessages by their BER length, which LDAP requires in the definite form.
struct LDAPFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer

    /// The length of the message at the start of the buffer with its tag and length octets, or nil while incomplete.
    static func frameLength(_ buffer: ByteBuffer) throws -> Int? {
        guard buffer.readableBytes >= 2, let tag = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
              let first = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self) else {
            return nil
        }
        guard tag == 0x30, first != 0x80 else {
            throw LDAPMessage.Failure.malformed
        }
        if first < 0x80 {
            return 2 + Int(first)
        }
        let count = Int(first & 0x7F)
        guard count <= 4 else {
            throw LDAPConnection.Failure.tooLarge
        }
        guard buffer.readableBytes >= 2 + count, let octets = buffer.getBytes(at: buffer.readerIndex + 2, length: count) else {
            return nil
        }
        let length = octets.reduce(0) { $0 << 8 | Int($1) }
        guard length <= LDAPConnection.maximumMessageBytes else {
            throw LDAPConnection.Failure.tooLarge
        }
        return 2 + count + length
    }

    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let length = try Self.frameLength(buffer), let frame = buffer.readSlice(length: length) else {
            return .needMoreData
        }
        context.fireChannelRead(wrapInboundOut(frame))
        return .continue
    }

    mutating func decodeLast(context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool) throws -> DecodingState {
        while try decode(context: context, buffer: &buffer) == .continue {}
        return .needMoreData
    }
}

/// Passes each complete message to the session and ends it when the channel fails or closes.
final class LDAPResponseHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation

    init(continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        continuation.yield(buffer.readBytes(length: buffer.readableBytes) ?? [])
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish(throwing: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }
}

/// Reads the answer to the StartTLS request (message ID 1) as the first bytes of the session and, in the same read on
/// the event loop, puts TLS in front of the pipeline and the message handlers behind it. Any byte after the answer that
/// arrives before TLS is in place ends the session, so no plaintext is read as part of the TLS session.
final class LDAPStartTLSHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let tls: () throws -> NIOSSLClientHandler
    private let handlers: (ChannelPipeline.SynchronousOperations) throws -> Void
    private let upgraded: EventLoopPromise<Void>
    private var buffer = ByteBuffer()

    init(
        tls: @escaping () throws -> NIOSSLClientHandler,
        handlers: @escaping (ChannelPipeline.SynchronousOperations) throws -> Void,
        upgraded: EventLoopPromise<Void>
    ) {
        self.tls = tls
        self.handlers = handlers
        self.upgraded = upgraded
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            guard let length = try LDAPFrameDecoder.frameLength(buffer) else {
                return
            }
            guard buffer.readableBytes == length, let bytes = buffer.readBytes(length: length) else {
                throw LDAPMessage.Failure.malformed
            }
            let message = try LDAPMessage.parse(bytes)
            guard message.id == 1, case .extended(let code) = message.response else {
                throw LDAPMessage.Failure.malformed
            }
            guard code == LDAPMessage.success else {
                throw LDAPMessage.Failure.result(code: code)
            }
            let pipeline = context.pipeline.syncOperations
            try pipeline.addHandler(tls(), position: .first)
            try handlers(pipeline)
            pipeline.removeHandler(context: context, promise: nil)
            upgraded.succeed()
        } catch {
            upgraded.fail(error)
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        upgraded.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        upgraded.fail(LDAPConnection.Failure.closed)
        context.fireChannelInactive()
    }
}

/// One LDAP session over TLS: connect, TLS or StartTLS, simple bind, then requests until the caller closes it.
///
/// The session never sends a bind before TLS is in place, and it closes itself at its deadline.
final class LDAPConnection {
    enum Failure: Error {
        /// The session ended before the answer arrived, including at the deadline.
        case closed
        case tooLarge
    }

    /// The TLS context, the name the certificate must carry, and the promise that TLS is in place.
    struct TLSSetup {
        let context: NIOSSLContext
        let serverName: String?
        let upgraded: EventLoopPromise<Void>
    }

    /// The largest message the session reads.
    static let maximumMessageBytes = 256 * 1024

    private let channel: any Channel
    private var responses: AsyncThrowingStream<[UInt8], any Error>.Iterator
    private var nextID = 1

    /// Closes the session without an unbind, from any task.
    var closer: @Sendable () -> Void {
        { [channel] in channel.close(promise: nil) }
    }

    private init(channel: any Channel, responses: AsyncThrowingStream<[UInt8], any Error>) {
        self.channel = channel
        self.responses = responses.makeAsyncIterator()
    }

    /// Opens a session that closes at `deadline`, upgrades it to TLS and binds with the credential.
    static func open(
        settings: DirectorySettings, context: NIOSSLContext, group: any EventLoopGroup, deadline: NIODeadline
    ) async throws -> LDAPConnection {
        // SNI takes a DNS name; NIOSSL checks an IP address against the certificate without it.
        let serverName = settings.host.utf8.allSatisfy { $0 == UInt8(ascii: ".") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            ? nil : settings.host
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self, throwing: (any Error).self)
        let security = settings.security
        let eventLoop = group.next()
        let upgraded = eventLoop.makePromise(of: Void.self)
        let channel: any Channel
        do {
            let tls = TLSSetup(context: context, serverName: serverName, upgraded: upgraded)
            channel = try await connect(settings: settings, eventLoop: eventLoop, deadline: deadline, continuation: continuation, tls: tls)
        } catch {
            upgraded.fail(error)
            continuation.finish(throwing: error)
            throw error
        }
        channel.eventLoop.scheduleTask(deadline: deadline) { channel.close(promise: nil) }
        let connection = LDAPConnection(channel: channel, responses: stream)
        do {
            if security == .startTLS {
                connection.nextID = 2
                try await channel.writeAndFlush(ByteBuffer(bytes: LDAPMessage.startTLSRequest(id: 1)))
                try await upgraded.futureResult.get()
            }
            let password = settings.password
            let id = try await connection.send { LDAPMessage.bindRequest(id: $0, name: settings.bindDN, password: password) }
            guard case .bind(let code) = try await connection.response(to: id) else {
                throw LDAPMessage.Failure.malformed
            }
            guard code == LDAPMessage.success else {
                throw LDAPMessage.Failure.result(code: code)
            }
        } catch {
            connection.close()
            throw error
        }
        return connection
    }

    /// Connects before the deadline with TLS in front for LDAPS, or with the StartTLS handler for StartTLS.
    private static func connect(
        settings: DirectorySettings,
        eventLoop: any EventLoop,
        deadline: NIODeadline,
        continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation,
        tls: TLSSetup
    ) async throws -> any Channel {
        let (context, serverName, upgraded) = (tls.context, tls.serverName, tls.upgraded)
        let security = settings.security
        return try await ClientBootstrap(group: eventLoop)
            .connectTimeout(max(deadline - .now(), .zero))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    let handlers: @Sendable (ChannelPipeline.SynchronousOperations) throws -> Void = { pipeline in
                        try pipeline.addHandlers(ByteToMessageHandler(LDAPFrameDecoder()), LDAPResponseHandler(continuation: continuation))
                    }
                    switch security {
                    case .tls:
                        try pipeline.addHandler(NIOSSLClientHandler(context: context, serverHostname: serverName))
                        try handlers(pipeline)
                        upgraded.succeed()
                    case .startTLS:
                        try pipeline.addHandler(LDAPStartTLSHandler(
                            tls: { try NIOSSLClientHandler(context: context, serverHostname: serverName) },
                            handlers: handlers,
                            upgraded: upgraded
                        ))
                    }
                }
            }
            .connect(host: settings.host, port: settings.port)
            .get()
    }

    /// Writes a request with the next message ID and returns that ID.
    func send(_ request: (Int) -> [UInt8]) async throws -> Int {
        let id = nextID
        nextID += 1
        try await channel.writeAndFlush(ByteBuffer(bytes: request(id)))
        return id
    }

    /// The next response to the request with the ID.
    func response(to id: Int) async throws -> LDAPMessage.Response {
        while true {
            guard let bytes = try await responses.next() else {
                throw Failure.closed
            }
            let message = try LDAPMessage.parse(bytes)
            if message.id == id {
                return message.response
            }
        }
    }

    /// Sends an unbind without waiting and closes the session.
    func close() {
        let unbind = ByteBuffer(bytes: LDAPMessage.unbindRequest(id: nextID))
        let channel = channel
        channel.writeAndFlush(unbind).whenComplete { _ in channel.close(promise: nil) }
    }
}
