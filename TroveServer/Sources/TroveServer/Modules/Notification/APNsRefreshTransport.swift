//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import AsyncHTTPClient
import Foundation
import JWTKit
import NIOCore
import NIOHTTP1
import Vapor


/// Sends background notifications to APNs over HTTP/2 with an ES256 provider token.
struct APNsRefreshTransport: RefreshNotificationTransport {
    private struct ProviderTokenPayload: JWTPayload {
        let iss: IssuerClaim
        let iat: IssuedAtClaim

        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    private struct Rejection: Decodable {
        let reason: String
        let timestamp: Int64?
    }

    /// Concurrent sends share a signing task until its token is due for renewal.
    actor ProviderToken {
        private let mint: @Sendable (Date) async throws -> String
        private var signing: Task<String, any Error>?
        private var issuedAt: Date?

        init(mint: @escaping @Sendable (Date) async throws -> String) {
            self.mint = mint
        }

        func signingTask(now: Date = Date()) -> Task<String, any Error> {
            if let signing {
                guard let issuedAt else {
                    return signing
                }
                if now >= issuedAt, now.timeIntervalSince(issuedAt) < 2400 {
                    return signing
                }
            }
            let issued = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
            issuedAt = nil
            let task = Task {
                do {
                    let token = try await mint(issued)
                    issuedAt = issued
                    return token
                } catch {
                    signing = nil
                    throw error
                }
            }
            signing = task
            return task
        }

        func invalidate(_ rejected: Task<String, any Error>) {
            if signing == rejected {
                signing = nil
                issuedAt = nil
            }
        }
    }

    private let configuration: RefreshNotificationConfiguration
    private let client: HTTPClient
    private let token: ProviderToken

    init(application: Application, configuration: RefreshNotificationConfiguration) throws {
        try application.outboundTransport.validateEndpoint(configuration.environment.endpoint)
        self.configuration = configuration
        // The shared client negotiates HTTP/2 through ALPN, which APNs requires.
        self.client = application.http.client.shared
        self.token = ProviderToken { issuedAt in
            let keys = JWTKeyCollection()
            let kid = JWKIdentifier(string: configuration.keyID)
            await keys.add(ecdsa: configuration.signingIdentity, kid: kid)
            return try await keys.sign(ProviderTokenPayload(iss: .init(value: configuration.teamID), iat: .init(value: issuedAt)), kid: kid)
        }
    }

    private static func reason(_ body: ByteBuffer) -> String? {
        try? JSONDecoder().decode(Rejection.self, from: Data(body.readableBytesView)).reason
    }

    static func unregistered(_ body: Data, now: Date = Date()) -> RefreshNotificationOutcome {
        guard let rejection = try? JSONDecoder().decode(Rejection.self, from: body),
              ["Unregistered", "ExpiredToken"].contains(rejection.reason),
              let milliseconds = rejection.timestamp, milliseconds > 0 else {
            return .failed
        }
        let invalidatedAt = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        guard invalidatedAt <= now else {
            return .failed
        }
        return .unregistered(at: invalidatedAt)
    }

    func send(_ notification: RefreshNotification) async -> RefreshNotificationOutcome {
        guard RefreshNotification.isValidDeviceToken(notification.deviceToken) else {
            return .invalidDeviceToken
        }
        do {
            var request = HTTPClientRequest(url: configuration.environment.endpoint + "/3/device/" + notification.deviceToken)
            request.method = .POST
            let signing = await token.signingTask()
            request.headers.add(name: "authorization", value: "bearer " + (try await signing.value))
            request.headers.add(name: "apns-topic", value: configuration.topic)
            request.headers.add(name: "apns-push-type", value: notification.pushType)
            request.headers.add(name: "apns-priority", value: String(notification.priority))
            request.headers.add(name: "apns-expiration", value: RefreshNotification.expirationHeader)
            request.headers.add(name: "content-type", value: "application/json")
            request.body = .bytes(ByteBuffer(data: notification.payload))
            let response = try await client.execute(request, timeout: .seconds(15))
            let body = try await response.body.collect(upTo: 4096)
            switch response.status.code {
            case 200:
                return .delivered
            case 410:
                return Self.unregistered(Data(body.readableBytesView))
            case 400 where Self.reason(body) == "BadDeviceToken":
                return .invalidDeviceToken
            case 403 where Self.reason(body) == "ExpiredProviderToken":
                await token.invalidate(signing)
                return .failed
            default:
                return .failed
            }
        } catch {
            return .failed
        }
    }
}
