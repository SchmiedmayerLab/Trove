// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension InferenceConnectionService {
    struct TeamCredential: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case revision = "id"
        }

        let revision: UUID
        let reference: ManagedInferenceCredentialStore.Reference

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            revision = try fields.decode(UUID.self, forKey: .revision)
            reference = try .init(from: decoder)
        }
    }

    enum SelectedCredential: Sendable {
        case team(TeamCredential)
        case assigned(assignmentID: UUID, binding: PlatformCredentialRotation.Binding, reference: ManagedCredentialVault.Reference)

        var teamVersionID: UUID? {
            guard case .team(let version) = self else {
                return nil
            }
            return version.revision
        }

        var assignmentID: UUID? {
            guard case let .assigned(assignmentID, _, _) = self else {
                return nil
            }
            return assignmentID
        }

        var platformVersionID: UUID? {
            guard case let .assigned(_, binding, _) = self else {
                return nil
            }
            return binding.versionID
        }

        var revision: UUID {
            switch self {
            case .team(let version): version.revision
            case let .assigned(_, binding, _): binding.versionID
            }
        }

        func matches(_ other: Self) -> Bool {
            switch (self, other) {
            case let (.team(expected), .team(active)):
                expected.revision == active.revision && expected.reference == active.reference
            case let (.assigned(expectedID, expected, reference), .assigned(activeID, active, activeReference)):
                expectedID == activeID && expected.credentialID == active.credentialID
                    && expected.versionID == active.versionID && reference == activeReference
            default:
                false
            }
        }

        func read(
            route: Route, groupID: UUID, connectionID: UUID, authorize: @escaping HostedAuthoringDispatchGate.Authorization
        ) async throws -> Data {
            switch self {
            case .team(let version):
                let store = try await route.credentialStore(groupID, connectionID)
                return try await store.access(
                    version.reference,
                    context: .init(groupID: groupID, connectionID: connectionID, credentialRevision: version.revision),
                    authorize: authorize
                )
            case let .assigned(_, binding, reference):
                guard let makeVault = route.platformCredentialVault else { throw Failure.unavailable }
                let vault = try makeVault(binding.credentialID)
                return try await vault.access(reference) { keyID in
                    try binding.authenticatedData(resource: reference.resource, keyID: keyID)
                } validate: { bytes in
                    guard ManagedInferenceCredentialStore.isValidCredential(bytes) else { throw Failure.unavailable }
                } authorize: { submit in
                    try await authorize { try submit() }
                }
            }
        }
    }

    /// The caller holds the connection and reviewed route locks.
    static func activeCredential(
        _ connection: Connection,
        target: (groupID: UUID, connectionID: UUID),
        route: Route,
        on transaction: any Database,
        sql: any SQLDatabase
    ) async throws -> SelectedCredential {
        if let assignmentID = connection.platformAssignmentID {
            guard let versionID = connection.platformVersionID, connection.selectionID != nil,
                  route.platformCredentialVault != nil else { throw Failure.unavailable }
            let reviewed = ReviewedCredentialRoute(
                id: connection.routeID, generation: route.generation, evidenceSHA256: route.evidenceSHA256
            )
            let reviewedTarget = try reviewed.target()
            do {
                let version = try await IntegrationCredentialRepository.resolve(
                    .platformAssignment(assignmentID),
                    groupID: target.groupID,
                    target: reviewedTarget,
                    on: transaction,
                    expectedVersionID: versionID
                )
                let binding = PlatformCredentialRotation.Binding(
                    credentialID: version.credentialID, versionID: version.versionID, target: reviewedTarget
                )
                return .assigned(assignmentID: assignmentID, binding: binding, reference: version.reference)
            } catch IntegrationCredentialRepository.Failure.unavailable {
                throw Failure.unavailable
            }
        }
        let locks: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR SHARE NOWAIT" : ""
        let credential = try await sql.raw("""
            SELECT id, secret_resource, CAST(secret_version AS BIGINT) AS secret_version, aws_secret_arn, aws_secret_version
            FROM inference_credential_versions WHERE connection_id = \(bind: target.connectionID) AND state = 'active' \(locks)
            """)
            .first(decoding: TeamCredential.self)
        guard let credential else { throw Failure.unavailable }
        return .team(credential)
    }
}
