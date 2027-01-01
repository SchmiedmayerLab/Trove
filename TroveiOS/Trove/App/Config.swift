//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient
import TroveAPITypes


enum Config {
    #if DEBUG
    static let isRelease = false
    #else
    static let isRelease = true
    #endif

    /// Every build configuration selects its endpoints through the same function, so the unit tests cover it.
    static let environment = selectEnvironment(
        release: isRelease,
        hostname: Bundle.main.object(forInfoDictionaryKey: "TroveHostname") as? String,
        launchEnvironment: ProcessInfo.processInfo.environment
    )

    static var apiBaseURL: URL { environment.apiBaseURL }
    static var keycloakIssuer: URL { environment.keycloakIssuer }
    /// An operator-approved HTTPS callback requires the matching Associated Domains entitlement.
    static var providerRedirectURI: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TroveProviderRedirectURI") as? String,
              let url = URL(string: value), (try? ProviderAuthorizationCallback.redirectComponents(url)) != nil else {
            return nil
        }
        return url
    }

    static var keycloakClientID: String { "trove-app" }
    static var keycloakRedirectScheme: String { "trove" }
    static var keycloakRedirectURI: URL {
        guard let url = URL(string: "\(keycloakRedirectScheme)://callback") else {
            preconditionFailure("The redirect scheme does not form a valid URL")
        }
        return url
    }

    /// A Release build uses the deployment that the `TROVE_HOSTNAME` build setting names; an invalid value is a build mistake.
    /// Only other builds use the local stack, and only they accept endpoint overrides from their launch environment.
    static func selectEnvironment(release: Bool, hostname: String?, launchEnvironment: [String: String]) -> Environment {
        guard release else {
            return Environment(
                apiBaseURL: endpointOverride(named: "TROVE_API_BASE_URL", in: launchEnvironment)
                    ?? endpoint("http://localhost:8080/api/v0"),
                keycloakIssuer: endpointOverride(named: "TROVE_KEYCLOAK_ISSUER", in: launchEnvironment)
                    ?? endpoint("http://localhost:8180/realms/trove")
            )
        }
        guard let deployment = deploymentURL(hostname: hostname) else {
            preconditionFailure("TROVE_HOSTNAME is not a valid hostname")
        }
        // The paths mirror the ingress routes in TroveInfrastructure; keep them in step when the deployment moves.
        return Environment(apiBaseURL: deployment.appending(path: "api/v0"), keycloakIssuer: deployment.appending(path: "auth/realms/trove"))
    }

    /// Accepts a bare hostname only, so a build setting cannot select another scheme, port, path or an IP address.
    /// DNS labels have up to 63 characters without a hyphen at either end, the last label has letters only,
    /// and a name has at most 253 characters.
    static func deploymentURL(hostname: String?) -> URL? {
        guard let hostname, hostname.count <= 253,
              hostname.wholeMatch(of: #/[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+/#) != nil,
              hostname.split(separator: ".").last?.allSatisfy({ ("a"..."z").contains($0) }) == true else {
            return nil
        }
        return URL(string: "https://\(hostname)")
    }

    private static func endpointOverride(named name: String, in launchEnvironment: [String: String]) -> URL? {
        guard let value = launchEnvironment[name] else {
            return nil
        }
        guard let url = URL(string: value),
              let scheme = url.scheme,
              ["http", "https"].contains(scheme),
              url.host != nil else {
            preconditionFailure("Invalid endpoint override for \(name)")
        }
        return url
    }

    /// The local endpoints are compile-time constants, so a failure here is a build mistake.
    private static func endpoint(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            preconditionFailure("Not a valid built-in endpoint: \(string)")
        }
        return url
    }
}

extension Config {
    struct Environment: Equatable {
        let apiBaseURL: URL
        let keycloakIssuer: URL
    }
}


extension Config {
    /// Signed application configuration; debug launch overrides exercise bounded-capacity behavior.
    static func collectionCapacity() throws -> EventDeliveryCapacityConfiguration {
        let key = "TroveCollectionCapacity"
        var values: [String: String] = [:]
        if let configured = Bundle.main.object(forInfoDictionaryKey: key) {
            guard let settings = configured as? [String: String] else { throw DeliveryJournalError.invalidConfiguration }
            values = settings
        }
        #if DEBUG
        for setting in CollectionCapacitySetting.allCases {
            if let value = ProcessInfo.processInfo.environment[setting.rawValue] { values[setting.rawValue] = value }
        }
        #endif
        return try EventDeliveryCapacityConfiguration(settings: values)
    }
}
