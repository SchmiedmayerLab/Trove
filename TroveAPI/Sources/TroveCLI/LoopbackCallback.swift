//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


#if canImport(Darwin)
import Darwin


#elseif canImport(Glibc)
import Glibc


#endif


/// Receives the one authorization response on the registered loopback redirect URI.
///
/// The listener binds only `127.0.0.1`. Requests for other paths get 404 and the wait continues.
/// A callback with an error, a missing code or a state other than this login's fails the login.
final class LoopbackCallback: @unchecked Sendable {
    enum Outcome: Equatable {
        case ignore
        case failure(CLIError)
        case code(String)
    }

    static let port: UInt16 = 8765
    static let path = "/oauth/callback"

    #if canImport(Glibc)
    private static let noSignal = Int32(MSG_NOSIGNAL)
    #else
    private static let noSignal: Int32 = 0
    #endif

    private let descriptor: Int32

    /// Binds the fixed port before the browser is opened, so a busy port fails the login immediately.
    init(port: UInt16 = LoopbackCallback.port) throws {
        #if canImport(Darwin)
        let socketType = SOCK_STREAM
        #else
        let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        let descriptor = socket(AF_INET, socketType, 0)
        guard descriptor >= 0 else {
            throw CLIError.callbackUnavailable
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var reuse: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else {
            close(descriptor)
            throw CLIError.callbackUnavailable
        }
        self.descriptor = descriptor
    }

    /// Decides what one request target means for the login waiting on `state`.
    static func evaluate(target: String, state: String) -> Outcome {
        guard let components = URLComponents(string: target), components.host == nil, components.path == path else {
            return .ignore
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches[0].value : nil
        }
        // Every callback for this path ends the login; only one matching this login's state yields a code.
        guard !items.contains(where: { $0.name == "error" }) else {
            return .failure(.loginDenied)
        }
        guard let received = value("state"), received == state,
              let code = value("code"), !code.isEmpty, code.utf8.count <= 4096 else {
            return .failure(.loginFailed)
        }
        return .code(code)
    }

    /// The request target of a `GET` request line, from a bounded request head.
    static func requestTarget(_ head: Data) -> String? {
        guard let text = String(data: head, encoding: .utf8),
              let line = text.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return nil
        }
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else {
            return nil
        }
        return String(parts[1])
    }

    private static func readHead(_ connection: Int32) -> Data {
        var head = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while head.count < 16_384 {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else {
                break
            }
            head.append(contentsOf: buffer[0..<count])
            if head.contains(Data("\r\n\r\n".utf8)) {
                break
            }
        }
        return head
    }

    private static func respond(_ connection: Int32, status: String, text: String) {
        let body = Data(text.utf8)
        let response = Data((
            "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
                + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        ).utf8) + body
        response.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                // swiftlint:disable:next force_unwrapping
                let sent = send(connection, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, noSignal)
                guard sent > 0 else {
                    return
                }
                offset += sent
            }
        }
    }

    /// Waits on a background thread, so the cooperative thread pool stays free.
    func authorizationCode(state: String, timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                continuation.resume(with: Result { try self.wait(state: state, deadline: Date().addingTimeInterval(timeout)) })
            }
            thread.start()
        }
    }

    private func wait(state: String, deadline: Date) throws -> String {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CLIError.loginTimedOut
            }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining, 1) * 1000))
            guard ready > 0 else {
                if ready < 0 && errno != EINTR {
                    throw CLIError.callbackUnavailable
                }
                continue
            }
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else {
                continue
            }
            defer { close(connection) }
            var limit = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            #if canImport(Darwin)
            var noSignal: Int32 = 1
            _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            #endif
            guard let target = Self.requestTarget(Self.readHead(connection)) else {
                Self.respond(connection, status: "400 Bad Request", text: "Unsupported request.")
                continue
            }
            switch Self.evaluate(target: target, state: state) {
            case .ignore:
                Self.respond(connection, status: "404 Not Found", text: "Not found.")
            case .failure(let error):
                Self.respond(connection, status: "400 Bad Request", text: "Sign-in failed. Return to the terminal.")
                throw error
            case .code(let code):
                Self.respond(
                    connection,
                    status: "200 OK",
                    text: "Authorization received. Return to the terminal, which reports whether sign-in succeeded."
                )
                return code
            }
        }
    }

    deinit {
        close(descriptor)
    }
}
