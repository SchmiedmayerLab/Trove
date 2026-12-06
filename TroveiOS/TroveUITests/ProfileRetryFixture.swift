//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Network
import XCTest


/// Holds the app's profile GETs and forwards successful reads to the seeded local API.
@MainActor
final class ProfileRetryFixture {
    private static let profilePath = "/api/v0/participant/profile"
    private static let browsePaths = ["/api/v0/participant/studies", "/api/v0/participant/enrollments"]

    private let listener: NWListener
    private var nextProfileLoad: XCTestExpectation?
    private var nextStudyList: XCTestExpectation?
    private var pendingProfile: (URLRequest, NWConnection)?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> String {
        let ready = XCTestExpectation(description: "The loopback profile fixture is listening")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            Task { @MainActor in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.receiveHeader(from: connection)
            }
        }
        listener.start(queue: .main)
        guard await XCTWaiter.fulfillment(of: [ready], timeout: 5) == .completed else {
            throw URLError(.cannotConnectToHost)
        }
        let port = try XCTUnwrap(listener.port)
        return "http://127.0.0.1:\(port.rawValue)/api/v0"
    }

    func stop() {
        pendingProfile?.1.cancel()
        listener.cancel()
    }

    func expectProfileLoad() -> XCTestExpectation {
        let requested = XCTestExpectation(description: "The app requested the current profile")
        nextProfileLoad = requested
        return requested
    }

    func expectStudyList() -> XCTestExpectation {
        let requested = XCTestExpectation(description: "The recovered account loaded the seeded study list")
        nextStudyList = requested
        return requested
    }

    func finishProfileLoad(recover: Bool) async throws {
        let (request, connection) = try XCTUnwrap(pendingProfile)
        pendingProfile = nil
        if recover {
            let status = await forwardRead(request, to: connection)
            XCTAssertEqual(status, 200, "Recovery must return the existing profile from the seeded API.")
        } else {
            await respond(503, to: connection)
        }
    }

    private func receiveHeader(from connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] bytes, _, finished, error in
            Task { @MainActor in
                guard let self, let bytes, error == nil else {
                    connection.cancel()
                    return
                }
                let header = buffered + bytes
                if let end = header.range(of: Data("\r\n\r\n".utf8)) {
                    await self.handle(String(decoding: header[..<end.lowerBound], as: UTF8.self), from: connection)
                } else if !finished, header.count < 16_384 {
                    self.receiveHeader(from: connection, buffered: header)
                } else {
                    connection.cancel()
                }
            }
        }
    }

    private func handle(_ header: String, from connection: NWConnection) async {
        let lines = header.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ")
        guard let requestLine, requestLine.count == 3, requestLine[0] == "GET",
              let target = URLComponents(string: String(requestLine[1])), target.scheme == nil, target.host == nil,
              ([Self.profilePath] + Self.browsePaths).contains(target.path),
              var upstream = URLComponents(string: "http://127.0.0.1:8080") else {
            await respond(404, to: connection)
            return
        }
        let path = target.path
        upstream.path = path
        upstream.percentEncodedQuery = target.percentEncodedQuery
        guard let upstreamURL = upstream.url else {
            await respond(404, to: connection)
            return
        }
        var request = URLRequest(url: upstreamURL, timeoutInterval: 10)
        if let authorization = lines.first(where: { $0.lowercased().hasPrefix("authorization: ") }) {
            request.setValue(String(authorization.dropFirst("authorization: ".count)), forHTTPHeaderField: "Authorization")
        }
        if path == Self.profilePath {
            guard let requested = nextProfileLoad else {
                await respond(503, to: connection)
                return
            }
            nextProfileLoad = nil
            pendingProfile = (request, connection)
            requested.fulfill()
        } else {
            let status = await forwardRead(request, to: connection)
            if path == Self.browsePaths[0], let requested = nextStudyList {
                nextStudyList = nil
                XCTAssertEqual(status, 200, "The real API must return the seeded study list.")
                requested.fulfill()
            }
        }
    }

    private func forwardRead(_ request: URLRequest, to connection: NWConnection) async -> Int {
        let result = try? await URLSession.shared.data(for: request)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? 502
        await respond(status, to: connection, body: status == 200 ? result?.0 ?? Data() : Data())
        return status
    }

    private func respond(_ status: Int, to connection: NWConnection, body: Data = Data()) async {
        let headers = [
            "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close"
        ].joined(separator: "\r\n")
        let response = Data("\(headers)\r\n\r\n".utf8) + body
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
                done.resume()
            })
        }
    }
}
