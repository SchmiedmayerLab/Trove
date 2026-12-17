//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Vapor


public struct KeycloakConfiguration: Sendable {
    /// The researcher realm, which also holds the server's own client for the admin API.
    public var researcherRealm: String
    public var researcherIssuer: String
    public var participantRealm: String
    public var participantIssuer: String
    public var apiAudience: String
    public var url: String
    public var clientId: String
    public var clientSecret: String
    public var researcherRole: String
    public var participantRole: String
    var clientPolicy: KeycloakClientPolicy

    /// Refuses a configuration in which the two realms or their roles cannot be told apart, or in which an
    /// issuer does not name its realm.
    var tokenPolicy: KeycloakTokenPolicy {
        get throws {
            guard !researcherRealm.isEmpty, !participantRealm.isEmpty, !researcherRole.isEmpty, !participantRole.isEmpty,
                  // String comparison treats canonically equivalent names as equal, like the role checks that read them.
                  researcherRealm != participantRealm, researcherRole != participantRole,
                  Self.issuer(researcherIssuer, names: researcherRealm), Self.issuer(participantIssuer, names: participantRealm) else {
                throw ServerError.internalServerError("Invalid token verification configuration")
            }
            return try KeycloakTokenPolicy(researcherIssuer: researcherIssuer, participantIssuer: participantIssuer, apiAudience: apiAudience)
        }
    }

    public init() {
        self.researcherRealm = Environment.Keycloak.researcherRealm
        self.researcherIssuer = Environment.Keycloak.researcherIssuer
        self.participantRealm = Environment.Keycloak.participantRealm
        self.participantIssuer = Environment.Keycloak.participantIssuer
        self.apiAudience = Environment.Keycloak.apiAudience
        self.url = Environment.Keycloak.url
        self.clientId = Environment.Keycloak.clientId
        self.clientSecret = Environment.Keycloak.clientSecret
        self.researcherRole = Environment.Keycloak.researcherRole
        self.participantRole = Environment.Keycloak.participantRole
        self.clientPolicy = .configured(
            dashboardClientID: Environment.get("VITE_KEYCLOAK_CLIENT_ID") ?? KeycloakClientPolicy.defaultDashboardClientID,
            development: Environment.appEnvironment == .development
        )
    }

    /// Explicit configuration supports isolated deployments and tests without changing process state.
    init(
        researcherRealm: String,
        researcherIssuer: String,
        participantRealm: String,
        participantIssuer: String,
        apiAudience: String,
        url: String,
        clientId: String,
        clientSecret: String,
        researcherRole: String,
        participantRole: String,
        clientPolicy: KeycloakClientPolicy = .production
    ) {
        self.researcherRealm = researcherRealm
        self.researcherIssuer = researcherIssuer
        self.participantRealm = participantRealm
        self.participantIssuer = participantIssuer
        self.apiAudience = apiAudience
        self.url = url
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.researcherRole = researcherRole
        self.participantRole = participantRole
        self.clientPolicy = clientPolicy
    }

    /// Whether a Keycloak issuer ends in `/realms/<realm>`, compared by bytes.
    private static func issuer(_ issuer: String, names realm: String) -> Bool {
        let suffix = Array("/realms/\(realm)".utf8)
        return Array(issuer.utf8).suffix(suffix.count).elementsEqual(suffix)
    }

    func name(of realm: KeycloakRealm) -> String {
        switch realm {
        case .researcher: researcherRealm
        case .participant: participantRealm
        }
    }

    func jwksURL(of realm: KeycloakRealm) -> String {
        "\(url)/realms/\(name(of: realm))/protocol/openid-connect/certs"
    }
}
