// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Brings the credential of a route generation to an active version, also while other runs and administrators change it.
extension InferenceProvisioning {
    private enum CredentialState: Sendable {
        /// No further step is needed or allowed.
        case settled(Credential)
        case confirmed(UUID)
        case pending(UUID)
        case empty(registered: Bool, previous: PreviousCredential?)
    }

    private struct VersionRow: Decodable {
        enum CodingKeys: String, CodingKey {
            case revoked, state
            case versionID = "version_id"
        }

        let revoked: Bool
        let versionID: UUID?
        let state: String?
    }

    /// Reads the credential with all of its versions in one statement, after the previous credential. In this order, a key
    /// that another run carried before the previous credential was revoked is always seen.
    private func observe(_ route: RouteRegistration) async throws -> CredentialState {
        try await service.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
            let previous = try await previousCredential(route, on: sql)
            let credentialID = Self.credentialID(routeID: route.id, generation: route.generation)
            let rows = try await sql.raw("""
                SELECT credential.revocation_audit_id IS NOT NULL AS revoked, version.id AS version_id, version.state
                FROM integration_credentials AS credential
                LEFT JOIN integration_credential_versions AS version ON version.credential_id = credential.id
                WHERE credential.id = \(bind: credentialID)
                """)
                .all(decoding: VersionRow.self)
            func version(in states: Set<String>) -> UUID? {
                rows.first { states.contains($0.state ?? "") }?.versionID
            }
            let state: CredentialState = if rows.contains(where: \.revoked) {
                .settled(.revoked)
            } else if version(in: ["active", "retired"]) != nil {
                .settled(.kept)
            } else if let confirmed = version(in: ["confirmed"]) {
                .confirmed(confirmed)
            } else if let pending = version(in: ["dispatching", "uncertain"]) {
                .pending(pending)
            } else if previous?.revoked == true {
                .settled(.previousRevoked)
            } else {
                .empty(registered: !rows.isEmpty, previous: previous)
            }
            return state
        }
    }

    /// Takes the step that the stored state asks for, and derives the outcome of a step that activated no version from the
    /// state after it, because another run or an administrator may have changed the credential meanwhile.
    func settleCredential(_ route: RouteRegistration, configured: InferenceConnectionService.Route) async throws -> Credential {
        var ended: (version: UUID, result: Result<Credential, any Error>)?
        // Each step runs once per version, and only a refused activation is repeated.
        for _ in 0..<5 {
            let attempt: UUID
            let step: () async throws -> Credential?
            switch try await observe(route) {
            case let .settled(credential):
                return credential
            case let .confirmed(version):
                attempt = version
                step = {
                    try await service.activateConfirmedPlatformCredential(firstWrite(version, of: route), access: access)
                    return .recovered
                }
            case let .pending(version):
                if let ended, ended.version == version {
                    return try ended.result.get()
                }
                attempt = version
                step = { try await recover(version, of: route) }
            case let .empty(registered, previous):
                // An unconfirmed write that is gone was refused in the run that sent it, so this run writes.
                if let credential = try ended?.result.get(), credential != .unconfirmed {
                    return credential
                }
                let version = UUID()
                attempt = version
                step = {
                    try await writeFirstVersion(version, of: route, registered: registered, previous: previous, configured: configured)
                }
            }
            do {
                let credential = try await step()
                if let credential, credential.isUsable {
                    return credential
                }
                ended = credential.map { (version: attempt, result: .success($0)) }
            } catch where !(error is CancellationError) {
                ended = (version: attempt, result: .failure(error))
            }
        }
        _ = try ended?.result.get()
        throw InferenceConnectionService.Failure.unavailable
    }

    /// Recovers a pending write. The run that reserved it may still store the version after a lookup found none, so only a
    /// second lookup, once that run can no longer be writing, makes the write unconfirmed. Nil when the version is no longer
    /// the pending one, so the caller reads the state again.
    private func recover(_ version: UUID, of route: RouteRegistration) async throws -> Credential? {
        let request = firstWrite(version, of: route)
        if try await service.recoverPlatformCredentialFirstWrite(request, access: access) {
            return .recovered
        }
        try await Task.sleep(for: longestWrite)
        guard case let .pending(current) = try await observe(route), current == version else {
            return nil
        }
        return try await service.recoverPlatformCredentialFirstWrite(request, access: access) ? .recovered : .unconfirmed
    }

    private func firstWrite(
        _ version: UUID, of route: RouteRegistration
    ) -> InferenceConnectionService.PlatformCredentialRotationRequest {
        .init(
            route: reviewed(route),
            credentialID: Self.credentialID(routeID: route.id, generation: route.generation),
            versionID: version,
            expectedVersionID: nil
        )
    }
}
