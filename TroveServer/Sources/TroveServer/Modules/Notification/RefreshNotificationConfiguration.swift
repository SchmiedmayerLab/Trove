//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import JWTKit


/// Operator-provided APNs settings. Without both files the server sends no notifications.
struct RefreshNotificationConfiguration: Sendable {
    enum Failure: Error { case invalidConfiguration }

    enum Environment: String, Decodable, Sendable {
        case sandbox
        case production

        var endpoint: String {
            switch self {
            case .sandbox: "https://api.sandbox.push.apple.com"
            case .production: "https://api.push.apple.com"
            }
        }
    }

    private struct Document: Decodable {
        let version: Int
        let keyID: String
        let teamID: String
        let topic: String
        let environment: Environment
    }

    let keyID: String
    let teamID: String
    let topic: String
    let environment: Environment
    let signingIdentity: ES256PrivateKey

    init(configuration: Data, privateKey pem: Data) throws {
        do {
            let document = try JSONDecoder().decode(Document.self, from: configuration)
            let identifier = #/^[A-Z0-9]{10}$/#
            guard document.version == 1,
                  document.keyID.wholeMatch(of: identifier) != nil, document.teamID.wholeMatch(of: identifier) != nil,
                  (1...255).contains(document.topic.utf8.count),
                  document.topic.wholeMatch(of: #/^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/#) != nil,
                  let text = String(data: pem, encoding: .utf8) else { throw Failure.invalidConfiguration }
            self.keyID = document.keyID
            self.teamID = document.teamID
            self.topic = document.topic
            self.environment = document.environment
            self.signingIdentity = try ES256PrivateKey(pem: text)
        } catch {
            throw Failure.invalidConfiguration
        }
    }

    /// `APNS_CONFIGURATION_FILE` names the settings and `APNS_KEY_FILE` the provider token signing key.
    /// Neither disables notifications; only one of them is a configuration error.
    static func load(environment: [String: String]) throws -> Self? {
        let configurationPath = environment["APNS_CONFIGURATION_FILE"]
        let keyPath = environment["APNS_KEY_FILE"]
        guard configurationPath != nil || keyPath != nil else {
            return nil
        }
        guard let configurationPath, let keyPath else { throw Failure.invalidConfiguration }
        do {
            return try .init(
                configuration: ProviderConfigurationFile.read(path: configurationPath),
                privateKey: ProviderConfigurationFile.read(path: keyPath, containsSecrets: true)
            )
        } catch {
            throw Failure.invalidConfiguration
        }
    }
}
