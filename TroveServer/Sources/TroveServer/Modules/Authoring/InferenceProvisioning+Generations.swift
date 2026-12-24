// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


/// Decisions of administrators that later generations of a route keep.
extension InferenceProvisioning {
    struct PreviousCredential: Decodable {
        enum CodingKeys: String, CodingKey {
            case id, adapter, target, operation, revoked, held
            case targetRevision = "target_revision"
            case active = "version_id"
            case resource = "secret_resource"
            case version = "secret_version"
            case arn = "secret_arn"
        }

        let id: UUID
        let adapter: String
        let target: String
        let targetRevision: String
        let operation: String
        let revoked: Bool
        /// Whether the credential ever had an active version, so it held a key.
        let held: Bool
        let active: UUID?
        let resource: String?
        let version: String?
        let arn: String?
    }

    /// The new generation's credential and the version that holds the carried key.
    struct CarriedCredential {
        let route: InferenceConnectionService.ReviewedCredentialRoute
        let id: UUID
        let written: UUID
    }

    private func creationByProvisioning() throws -> SQLQueryString {
        let actor = try access.currentActor().actor
        return "creation.actor_issuer = \(bind: actor.issuer) AND creation.actor_subject = \(bind: actor.subject)"
    }

    /// The credential that this command created for the latest earlier generation of the route that held a key, if any.
    /// A credential that never had an active version, such as one whose first write was refused, unconfirmed or revoked
    /// before it was settled, held no key and is skipped.
    func previousCredential(_ route: RouteRegistration, on sql: any SQLDatabase) async throws -> PreviousCredential? {
        let candidates = try await sql.raw("""
            SELECT credential.id, credential.adapter, credential.target, credential.target_revision, credential.operation,
                credential.revocation_audit_id IS NOT NULL AS revoked,
                EXISTS (
                    SELECT 1 FROM integration_credential_versions AS kept
                    WHERE kept.credential_id = credential.id AND kept.state IN ('active', 'retired')
                ) AS held,
                version.id AS version_id, version.secret_resource, version.secret_version, version.secret_arn
            FROM integration_credentials AS credential
            JOIN audit_events AS creation ON creation.id = credential.creation_audit_id
            LEFT JOIN integration_credential_versions AS version ON version.credential_id = credential.id AND version.state = 'active'
            WHERE credential.owner_group_id IS NULL AND credential.target = \(bind: route.id) AND \(try creationByProvisioning())
            """)
            .all(decoding: PreviousCredential.self)
        return candidates.compactMap { candidate -> (Int64, PreviousCredential)? in
            guard candidate.held, let prefix = candidate.targetRevision.split(separator: ":").first, let generation = Int64(prefix),
                  generation < route.generation, candidate.id == Self.credentialID(routeID: route.id, generation: generation) else {
                return nil
            }
            return (generation, candidate)
        }
        .max { $0.0 < $1.0 }?.1
    }

    /// Writes the first version of the generation's credential: the key of the previous generation's active credential,
    /// none when an administrator revoked that credential, and otherwise the key from the source.
    func writeFirstVersion(
        _ route: RouteRegistration, credentialID: UUID, registered: Bool, configured: InferenceConnectionService.Route
    ) async throws -> Credential {
        guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
        let reviewed = InferenceConnectionService.ReviewedCredentialRoute(
            id: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256
        )
        let source: (Credential, ReadCredential)
        switch try await previousCredential(route, on: sql) {
        case let previous? where previous.revoked:
            return .previousRevoked
        case let previous? where previous.active != nil:
            source = (.carried, { try await carriedKey(previous, configured: configured) })
        default:
            guard let readCredential else {
                return .noSource
            }
            source = (.imported, readCredential)
        }
        if !registered {
            try await service.changePlatformCredential(.register(id: credentialID, label: Self.credentialLabel), route: reviewed, access: access)
        }
        let request = InferenceConnectionService.PlatformCredentialRotationRequest(
            route: reviewed, credentialID: credentialID, versionID: UUID(), expectedVersionID: nil
        )
        let written: UUID
        do {
            written = try await service.rotatePlatformCredential(request, credential: try await source.1(), access: access)
        } catch ManagedCredentialVault.Failure.writeUnconfirmed {
            return .unconfirmed
        } catch let ManagedCredentialVault.Failure.rejected(code) {
            return .refused(code)
        }
        guard source.0 == .carried, let carried = try await previousCredential(route, on: sql) else {
            return source.0
        }
        return try await followPrevious(carried, credential: CarriedCredential(route: reviewed, id: credentialID, written: written))
    }

    /// An administrator may revoke the previous credential while its key is carried over; the revocation then revokes
    /// the new credential too. The carried read holds the previous credential's row, so only a revocation after that read
    /// and before the activation reaches this check. A rotation cannot happen meanwhile: the service rotates a credential
    /// only while the route generation that it belongs to is registered, and this run registered the next one first.
    private func followPrevious(_ previous: PreviousCredential, credential: CarriedCredential) async throws -> Credential {
        guard previous.revoked else {
            return .carried
        }
        try await service.changePlatformCredential(
            .revoke(id: credential.id, expected: .init(active: credential.written, pending: nil)), route: credential.route, access: access
        )
        return .previousRevoked
    }

    /// Whether an administrator revoked the previous credential before this run settled the first write of an earlier one.
    /// That write may have carried the revoked key, so the new credential is revoked too.
    func settledAfterRevocation(
        _ route: RouteRegistration, credentialID: UUID, versionID: UUID, on sql: any SQLDatabase
    ) async throws -> Bool {
        guard let previous = try await previousCredential(route, on: sql) else {
            return false
        }
        let reviewed = InferenceConnectionService.ReviewedCredentialRoute(
            id: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256
        )
        let credential = CarriedCredential(route: reviewed, id: credentialID, written: versionID)
        return try await followPrevious(previous, credential: credential) == .previousRevoked
    }

    /// Reads the key of the previous generation's active version from the vault and checks its binding.
    private func carriedKey(_ previous: PreviousCredential, configured: InferenceConnectionService.Route) async throws -> Data {
        guard let makeVault = configured.platformCredentialVault, let versionID = previous.active,
              let resource = previous.resource, let version = previous.version else {
            throw InferenceConnectionService.Failure.unavailable
        }
        let target = IntegrationCredentialRepository.Target(
            adapter: previous.adapter, target: previous.target, revision: previous.targetRevision, operation: previous.operation
        )
        let binding = PlatformCredentialRotation.Binding(credentialID: previous.id, versionID: versionID, target: target)
        let reference = ManagedCredentialVault.Reference(resource: resource, version: version, secretARN: previous.arn)
        return try await makeVault(previous.id).access(reference) { keyID in
            try binding.authenticatedData(resource: resource, keyID: keyID)
        } validate: { bytes in
            guard ManagedInferenceCredentialStore.isValidCredential(bytes) else { throw ManagedInferenceCredentialStore.Failure.invalidCredential }
        } authorize: { submit in
            // Hold the previous credential while the read is handed to the vault, and only while it is unrevoked and
            // its active version is the one read.
            try await service.database.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                let sql = try await IntegrationCredentialRepository.lockPlatformCredential(previous.id, target: target, on: transaction)
                let active = try await sql.raw("""
                    SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: previous.id) AND state = 'active'
                    """)
                    .first(decodingColumn: "id", as: UUID.self)
                guard active == versionID else { throw InferenceConnectionService.Failure.policyChanged }
                try submit()
            }
        }
    }

    /// Whether the team's latest assignment of a credential that this command created for any generation of the route
    /// is revoked. A later assignment, such as one that an administrator restored, decides.
    func assignmentWasRevoked(_ groupID: UUID, routeID: String, on sql: any SQLDatabase) async throws -> Bool {
        let latest = try await sql.raw("""
            SELECT assignment.revocation_audit_id IS NOT NULL AS revoked FROM integration_credential_assignments AS assignment
            JOIN integration_credentials AS credential ON credential.id = assignment.credential_id
            JOIN audit_events AS creation ON creation.id = credential.creation_audit_id
            JOIN audit_events AS granting ON granting.id = assignment.grant_audit_id
            WHERE assignment.group_id = \(bind: groupID)
                AND credential.owner_group_id IS NULL AND credential.target = \(bind: routeID) AND \(try creationByProvisioning())
            ORDER BY granting.occurred_at DESC
            LIMIT 1
            """)
            .first(decodingColumn: "revoked", as: Bool.self)
        return latest == true
    }

    /// Whether the team's latest eligibility record, under the latest default of the route with a record for the team, is
    /// a revocation. A later grant, such as one that an administrator restored, decides.
    func defaultWasRevoked(_ groupID: UUID, routeID: String, on sql: any SQLDatabase) async throws -> Bool {
        // A selection audit names `PRIOR-REVISION:ROUTE:GENERATION:EVIDENCE`; the prior revision has 36 characters.
        let prefix = routeID + ":"
        let latest = try await sql.raw("""
            SELECT grant_state.eligible FROM inference_platform_default_eligibility AS grant_state
            JOIN audit_events AS selection ON selection.target_id = grant_state.default_revision
                AND selection.action = 'inference.platform.default.changed'
            WHERE grant_state.group_id = \(bind: groupID)
                AND substr(selection.target_version, 38, length(\(bind: prefix))) = \(bind: prefix)
            ORDER BY selection.occurred_at DESC, grant_state.sequence DESC
            LIMIT 1
            """)
            .first(decodingColumn: "eligible", as: Bool.self)
        return latest == false
    }
}
