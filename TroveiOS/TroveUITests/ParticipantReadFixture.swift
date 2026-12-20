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


/// Forwards selected participant GETs to the seeded local API and stages one controlled response.
@MainActor
final class ParticipantReadFixture {
    enum Scenario {
        case profileRetry
        case unsupportedRevision
    }

    private static let profilePath = "/api/v0/participant/profile"
    private static let studiesPath = "/api/v0/participant/studies"
    private static let enrollmentsPath = "/api/v0/participant/enrollments"

    private let listener: NWListener
    private let scenario: Scenario
    private var nextProfileLoad: XCTestExpectation?
    private var nextStudyList: XCTestExpectation?
    private var nextEnrollmentList: XCTestExpectation?
    private var nextRevisionOffer: XCTestExpectation?
    private var pendingProfile: (URLRequest, NWConnection)?

    init(scenario: Scenario = .profileRetry) throws {
        self.scenario = scenario
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    private static func isRevisionOfferPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count == 6 && parts.prefix(4).elementsEqual(["api", "v0", "participant", "enrollments"])
            && UUID(uuidString: String(parts[4])) != nil && parts[5] == "revision-offers"
    }

    private static func incompatibleRevisionOffer(_ body: Data) throws -> Data {
        guard var offer = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              offer["offeredRevision"] as? Int == 2, offer["reconsentRequired"] as? Bool == true,
              offer["eligibility"] as? String == "eligible",
              var capabilities = offer["capabilities"] as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        capabilities["executionCapability"] = "grove-questionnaire-core-v99"
        offer["capabilities"] = capabilities
        return try JSONSerialization.data(withJSONObject: offer)
    }

    func start() async throws -> String {
        let ready = XCTestExpectation(description: "The loopback participant fixture is listening")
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

    func expectEnrollmentList() -> XCTestExpectation {
        let requested = XCTestExpectation(description: "The app received its current enrollments")
        nextEnrollmentList = requested
        return requested
    }

    func expectRevisionOffer() -> XCTestExpectation {
        let requested = XCTestExpectation(description: "The app received the incompatible revision offer")
        nextRevisionOffer = requested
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
              var upstream = URLComponents(string: "http://127.0.0.1:8080") else {
            await respond(404, to: connection)
            return
        }
        let path = target.path
        let revisionOffer = scenario == .unsupportedRevision && Self.isRevisionOfferPath(path)
        guard [Self.profilePath, Self.studiesPath, Self.enrollmentsPath].contains(path) || revisionOffer else {
            await respond(404, to: connection)
            return
        }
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
        if path == Self.profilePath && scenario == .profileRetry {
            guard let requested = nextProfileLoad else {
                await respond(503, to: connection)
                return
            }
            nextProfileLoad = nil
            pendingProfile = (request, connection)
            requested.fulfill()
        } else {
            let status = await forwardRead(request, to: connection, unsupportedOffer: revisionOffer)
            if path == Self.studiesPath, let requested = nextStudyList {
                nextStudyList = nil
                XCTAssertEqual(status, 200, "The real API must return the seeded study list.")
                requested.fulfill()
            }
            if path == Self.enrollmentsPath, let requested = nextEnrollmentList {
                nextEnrollmentList = nil
                XCTAssertEqual(status, 200, "The real API must return the seeded enrollment list.")
                requested.fulfill()
            }
            if revisionOffer && status == 200, let requested = nextRevisionOffer {
                nextRevisionOffer = nil
                requested.fulfill()
            }
        }
    }

    private func forwardRead(
        _ request: URLRequest, to connection: NWConnection, unsupportedOffer: Bool = false
    ) async -> Int {
        let result = try? await URLSession.shared.data(for: request)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? 502
        var body = status == 200 ? result?.0 ?? Data() : Data()
        if status == 200 && unsupportedOffer {
            do {
                body = try Self.incompatibleRevisionOffer(body)
            } catch {
                XCTFail("Expected the seeded, eligible second revision before changing its advertised capability.")
                await respond(502, to: connection)
                return 502
            }
        }
        await respond(status, to: connection, body: body)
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
