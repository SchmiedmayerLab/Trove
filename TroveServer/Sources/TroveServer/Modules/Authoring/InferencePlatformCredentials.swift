// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    struct ReviewedCredentialRoute: Sendable {
        fileprivate static let adapter = "inference"
        fileprivate static let operation = "questionnaire-authoring"

        let id: String
        let generation: Int64
        let evidenceSHA256: String

        func target() throws -> IntegrationCredentialRepository.Target {
            guard (1...120).contains(id.utf8.count), generation > 0, evidenceSHA256.utf8.count == 64,
                  evidenceSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw Failure.policyChanged
            }
            return .init(adapter: Self.adapter, target: id, revision: "\(generation):\(evidenceSHA256)", operation: Self.operation)
        }
    }

    enum PlatformCredentialChange: Sendable {
        case register(id: UUID, label: String)
        case assign(IntegrationCredentialRepository.Assignment)
        case revokeAssignment(IntegrationCredentialRepository.Assignment)
        case revoke(id: UUID, expected: IntegrationCredentialRepository.ReviewedVersions)
    }

    struct PlatformCredentialRotationRequest: Sendable {
        let route: ReviewedCredentialRoute
        let credentialID: UUID
        let versionID: UUID
        let expectedVersionID: UUID?
        /// The credential whose key a new version carries.
        var carriedFrom: UUID?
    }

    struct PlatformCredentialMetadata: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case id, label
            case routeID = "target"
            case targetRevision = "target_revision"
            case activeVersionID = "active_version_id"
            case pendingVersionID = "pending_version_id"
            case revoked
        }

        let id: UUID
        let label: String
        let routeID: String
        let targetRevision: String
        let activeVersionID: UUID?
        let pendingVersionID: UUID?
        let revoked: Bool
    }

    struct PlatformAssignmentMetadata: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case id
            case groupID = "group_id"
        }

        let id: UUID
        let groupID: UUID
    }

    struct CredentialPage: Sendable {
        let after: UUID?
        let limit: Int

        func cursor(column: SQLQueryString) throws -> SQLQueryString {
            guard (1...100).contains(limit) else { throw Failure.unavailable }
            if let after {
                return "AND \(column) > \(bind: after)"
            }
            return ""
        }
    }

    private func credentialRoute(matching reviewed: ReviewedCredentialRoute) throws -> Route {
        guard let route = configuredRoute(reviewed.id), route.generation == reviewed.generation,
              route.evidenceSHA256.utf8.elementsEqual(reviewed.evidenceSHA256.utf8) else { throw Failure.policyChanged }
        return route
    }

    private func lockPlatformCredentialRoute(
        _ reviewed: ReviewedCredentialRoute, on transaction: any Database
    ) async throws {
        let route = try credentialRoute(matching: reviewed)
        try await InferenceRouteRegistration.lock(reviewed.id, on: transaction)
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        try await IntegrationCredentialRepository.lockSQLiteCredentialWriter(on: sql)
        guard try await InferenceRouteRegistration.matches(reviewed.id, route, on: sql) else { throw Failure.policyChanged }
    }

    func preparePlatformCredentialAccess(context: AuthContext) async throws -> PlatformAdministrationAccess {
        try await authorization.preparePlatformAdministration(role: authorization.platformAdminRole, context: context)
    }

    private func refreshPlatformCredentialAuthority(
        _ access: PlatformAdministrationAccess
    ) async throws -> IntegrationCredentialRepository.PlatformAuthority {
        let refreshed = try await authorization.refreshPlatformAdministration(access, role: authorization.platformAdminRole)
        return refreshed.currentActor
    }

    func listPlatformCredentials(page: CredentialPage, access: PlatformAdministrationAccess) async throws -> [PlatformCredentialMetadata] {
        _ = try access.currentActor()
        guard let sql = database as? any SQLDatabase else { throw Failure.unavailable }
        let cursor = try page.cursor(column: "credential.id")
        let rows = try await sql.raw("""
            SELECT credential.id, credential.label, credential.target, credential.target_revision,
                version.id AS active_version_id, pending.id AS pending_version_id, (credential.revocation_audit_id IS NOT NULL) AS revoked
            FROM integration_credentials AS credential
            LEFT JOIN integration_credential_versions AS version ON version.credential_id = credential.id AND version.state = 'active'
                AND credential.revocation_audit_id IS NULL
            LEFT JOIN integration_credential_versions AS pending ON pending.credential_id = credential.id
                AND pending.state IN ('dispatching', 'uncertain', 'confirmed') AND credential.revocation_audit_id IS NULL
            WHERE credential.owner_group_id IS NULL AND credential.adapter = \(bind: ReviewedCredentialRoute.adapter)
                AND credential.operation = \(bind: ReviewedCredentialRoute.operation) \(cursor)
            ORDER BY credential.id
            LIMIT \(bind: page.limit)
            """)
            .all(decoding: PlatformCredentialMetadata.self)
        _ = try access.currentActor()
        return rows
    }

    func listPlatformAssignments(
        credentialID: UUID, page: CredentialPage, access: PlatformAdministrationAccess
    ) async throws -> [PlatformAssignmentMetadata] {
        _ = try access.currentActor()
        guard let sql = database as? any SQLDatabase else { throw Failure.unavailable }
        let cursor = try page.cursor(column: "assignment.id")
        let rows = try await sql.raw("""
            SELECT assignment.id, assignment.group_id
            FROM integration_credential_assignments AS assignment
            JOIN integration_credentials AS credential ON credential.id = assignment.credential_id
            WHERE assignment.credential_id = \(bind: credentialID) AND assignment.revocation_audit_id IS NULL
                AND credential.owner_group_id IS NULL AND credential.revocation_audit_id IS NULL
                AND credential.adapter = \(bind: ReviewedCredentialRoute.adapter)
                AND credential.operation = \(bind: ReviewedCredentialRoute.operation) \(cursor)
            ORDER BY assignment.id
            LIMIT \(bind: page.limit)
            """)
            .all(decoding: PlatformAssignmentMetadata.self)
        _ = try access.currentActor()
        return rows
    }

    func changePlatformCredential(
        _ change: PlatformCredentialChange, route reviewed: ReviewedCredentialRoute, access: PlatformAdministrationAccess
    ) async throws {
        guard !database.inTransaction else { throw Failure.unavailable }
        _ = try access.currentActor()
        let target = try reviewed.target()
        let refreshAuthority: IntegrationCredentialRepository.RefreshPlatformAuthority = {
            try await refreshPlatformCredentialAuthority(access)
        }
        try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            switch change {
            case let .register(id, label):
                guard try credentialRoute(matching: reviewed).platformCredentialVault != nil else { throw Failure.policyChanged }
                try await lockPlatformCredentialRoute(reviewed, on: transaction)
                try await IntegrationCredentialRepository.createPlatformCredential(
                    id: id, label: label, target: target, on: transaction, refreshAuthority: refreshAuthority
                )
            case .assign(let assignment):
                try await lockPlatformCredentialRoute(reviewed, on: transaction)
                try await IntegrationCredentialRepository.assignPlatformCredential(
                    assignment, target: target, on: transaction, refreshAuthority: refreshAuthority
                )
            case .revokeAssignment(let assignment):
                try await InferenceRouteRegistration.lock(reviewed.id, on: transaction)
                try await IntegrationCredentialRepository.revokePlatformAssignment(
                    assignment, target: target, on: transaction, refreshAuthority: refreshAuthority
                )
            case let .revoke(id, expected):
                try await InferenceRouteRegistration.lock(reviewed.id, on: transaction)
                try await IntegrationCredentialRepository.revokePlatformCredential(
                    id: id, target: target, expected: expected, on: transaction, refreshAuthority: refreshAuthority
                )
            }
        }
    }

    private func preparePlatformRotation(
        _ request: PlatformCredentialRotationRequest, access: PlatformAdministrationAccess
    ) throws -> (PlatformCredentialRotation, PlatformCredentialRotation.Binding) {
        _ = try access.currentActor()
        let reviewed = request.route
        let target = try reviewed.target()
        let route = try credentialRoute(matching: reviewed)
        guard let makeVault = route.platformCredentialVault else { throw Failure.policyChanged }
        let rotation = PlatformCredentialRotation(database: database, vault: try makeVault(request.credentialID)) { _, transaction in
            try await lockPlatformCredentialRoute(reviewed, on: transaction)
        } prepareAuthority: {
            try await refreshPlatformCredentialAuthority(access)
        }
        return (rotation, .init(
            credentialID: request.credentialID, versionID: request.versionID, target: target, carriedFrom: request.carriedFrom
        ))
    }

    func rotatePlatformCredential(
        _ request: PlatformCredentialRotationRequest, credential: Data, access: PlatformAdministrationAccess
    ) async throws -> UUID {
        let (rotation, binding) = try preparePlatformRotation(request, access: access)
        return try await rotation.rotate(credential, binding: binding, expectedVersionID: request.expectedVersionID) { bytes in
            guard ManagedInferenceCredentialStore.isValidCredential(bytes) else {
                throw ManagedInferenceCredentialStore.Failure.invalidCredential
            }
        }
    }

    /// Settles a first write whose outcome is unknown by locating the version that its attempt created, reading it and
    /// verifying its binding. False when the vault cannot locate versions or the attempt created none. A lookup that the
    /// secret store refuses is an error and leaves the attempt pending.
    func recoverPlatformCredentialFirstWrite(
        _ request: PlatformCredentialRotationRequest, access: PlatformAdministrationAccess
    ) async throws -> Bool {
        let (rotation, binding) = try preparePlatformRotation(request, access: access)
        let located: ManagedCredentialVault.Reference?
        do {
            located = try await rotation.locateFirstWrite(binding)
        } catch ManagedCredentialVault.Failure.rejected("ResourceNotFoundException") {
            return false
        }
        guard let located else {
            return false
        }
        _ = try await rotation.recover(binding, reference: located, expectedVersionID: nil, firstWrite: true)
        return true
    }

    func activateConfirmedPlatformCredential(
        _ request: PlatformCredentialRotationRequest, access: PlatformAdministrationAccess
    ) async throws {
        let (rotation, binding) = try preparePlatformRotation(request, access: access)
        _ = try await rotation.activateConfirmed(binding, expectedVersionID: request.expectedVersionID)
    }
}
