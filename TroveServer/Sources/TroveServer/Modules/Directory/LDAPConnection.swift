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

    /// The largest message the session reads.
    static let maximumMessageBytes = 256 * 1024
    /// The most messages a session reads; a search asks for at most ten entries.
    static let maximumMessages = 32

    private let channel: any Channel
    private var responses: AsyncThrowingStream<[UInt8], any Error>.Iterator
    private var nextID = 1
    private var messagesRead = 0
    private var deadlineTask: Scheduled<Void>?

    /// Closes the session without an unbind, from any task.
    var closer: @Sendable () -> Void {
        { [channel] in channel.close(promise: nil) }
    }

    init(channel: any Channel, responses: AsyncThrowingStream<[UInt8], any Error>) {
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
        let channel = try await connect(settings: settings, group: group, deadline: deadline, context: context, serverName: serverName)
        let deadlineTask = channel.eventLoop.scheduleTask(deadline: deadline) { channel.close(promise: nil) }
        // The session's handlers exist only on the connected channel, never on an attempt that lost the connection race.
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self, throwing: (any Error).self)
        let upgraded = channel.eventLoop.makePromise(of: Void.self)
        let connection = LDAPConnection(channel: channel, responses: stream)
        connection.deadlineTask = deadlineTask
        // A channel that closed before its handlers were added still ends the session's waits.
        channel.closeFuture.whenComplete { _ in
            upgraded.fail(Failure.closed)
            continuation.finish(throwing: Failure.closed)
        }
        do {
            try await channel.eventLoop.submit {
                let pipeline = channel.pipeline.syncOperations
                let handlers: (ChannelPipeline.SynchronousOperations) throws -> Void = { pipeline in
                    try pipeline.addHandlers(ByteToMessageHandler(LDAPFrameDecoder()), LDAPResponseHandler(continuation: continuation))
                }
                switch settings.security {
                case .tls:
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
            .get()
            if settings.security == .startTLS {
                connection.nextID = 2
                try await channel.writeAndFlush(ByteBuffer(bytes: LDAPMessage.startTLSRequest(id: 1)))
            }
            try await upgraded.futureResult.get()
            try await connection.bind(name: settings.bindDN, password: settings.password)
        } catch {
            upgraded.fail(error)
            continuation.finish(throwing: error)
            connection.close()
            throw error
        }
        return connection
    }

    /// Connects before the deadline, with TLS in front for LDAPS.
    private static func connect(
        settings: DirectorySettings, group: any EventLoopGroup, deadline: NIODeadline, context: NIOSSLContext, serverName: String?
    ) async throws -> any Channel {
        let security = settings.security
        return try await ClientBootstrap(group: group)
            .connectTimeout(max(deadline - .now(), .zero))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if security == .tls {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: serverName))
                    }
                }
            }
            .connect(host: settings.host, port: settings.port)
            .get()
    }

    /// Binds with the credential; called only once TLS is in place.
    private func bind(name: String, password: [UInt8]) async throws {
        let id = try await send { LDAPMessage.bindRequest(id: $0, name: name, password: password) }
        guard case .bind(let code) = try await response(to: id) else {
            throw LDAPMessage.Failure.malformed
        }
        guard code == LDAPMessage.success else {
            throw LDAPMessage.Failure.result(code: code)
        }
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
            messagesRead += 1
            guard messagesRead <= Self.maximumMessages else {
                throw LDAPMessage.Failure.malformed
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
        let (channel, deadlineTask) = (channel, deadlineTask)
        // The deadline stays until the channel closes, so a write that never completes still ends the session.
        channel.writeAndFlush(unbind).whenComplete { _ in
            channel.close(promise: nil)
            deadlineTask?.cancel()
        }
    }
}
