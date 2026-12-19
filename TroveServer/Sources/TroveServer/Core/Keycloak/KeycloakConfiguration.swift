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
    public var participantRole: String
    var clientPolicy: KeycloakClientPolicy
    /// The value of `KEYCLOAK_PLATFORM_ADMIN_ROLE`, which `platformAdminRole` validates.
    var configuredPlatformAdminRole: String?

    /// Refuses a configuration in which the two realms cannot be told apart, or in which an issuer does not name
    /// its realm.
    var tokenPolicy: KeycloakTokenPolicy {
        get throws {
            guard !researcherRealm.isEmpty, !participantRealm.isEmpty, !participantRole.isEmpty,
                  // String comparison treats canonically equivalent names as equal, like the role checks that read them.
                  researcherRealm != participantRealm,
                  Self.issuer(researcherIssuer, names: researcherRealm), Self.issuer(participantIssuer, names: participantRealm) else {
                throw ServerError.internalServerError("Invalid token verification configuration")
            }
            return try KeycloakTokenPolicy(researcherIssuer: researcherIssuer, participantIssuer: participantIssuer, apiAudience: apiAudience)
        }
    }

    /// The realm role of the researcher realm whose holders administer the teams and inference routes of the
    /// deployment. The server does not start without it, or when it is empty, longer than 255 bytes, has surrounding
    /// white space or control characters, equals the participant role, or is one of the roles that Keycloak gives every
    /// account of a realm by default.
    var platformAdminRole: String {
        get throws {
            let defaultRoles: Set<String> = ["offline_access", "uma_authorization", "default-roles-\(researcherRealm)"]
            guard let role = configuredPlatformAdminRole, !role.isEmpty, role.utf8.count <= 255,
                  role == role.trimmingCharacters(in: .whitespacesAndNewlines),
                  !role.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  role != participantRole, !defaultRoles.contains(role) else {
                throw ServerError.internalServerError("Invalid platform administrator role configuration")
            }
            return role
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
        self.participantRole = Environment.Keycloak.participantRole
        self.clientPolicy = .configured(
            dashboardClientID: Environment.get("VITE_KEYCLOAK_CLIENT_ID") ?? KeycloakClientPolicy.defaultDashboardClientID,
            development: Environment.appEnvironment == .development
        )
        self.configuredPlatformAdminRole = Environment.get("KEYCLOAK_PLATFORM_ADMIN_ROLE")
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
        participantRole: String,
        clientPolicy: KeycloakClientPolicy = .production,
        platformAdminRole: String? = nil
    ) {
        self.researcherRealm = researcherRealm
        self.researcherIssuer = researcherIssuer
        self.participantRealm = participantRealm
        self.participantIssuer = participantIssuer
        self.apiAudience = apiAudience
        self.url = url
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.participantRole = participantRole
        self.clientPolicy = clientPolicy
        self.configuredPlatformAdminRole = platformAdminRole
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
