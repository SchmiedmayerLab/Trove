// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Authenticates individual retained inference credentials in a fenced recovered database. The caller must establish
/// the complete required-version inventory and independently read each exact protected secret and keyring version.
enum RecoveryCredentialVerification {
    enum Failure: Error, Equatable { case unavailable }

    struct Evidence: Sendable, Equatable {
        let authenticatedVersions: Int
    }

    /// An independently verified, immutable provider version. The reference is matched to the recovered ledger below.
    struct ProtectedVersion: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let reference: ManagedCredentialVault.Reference
        let envelope: Data

        var description: String { "RecoveryCredentialVerification.ProtectedVersion(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: EmptyCollection<(label: String?, value: Any)>()) }
    }

    private struct InferenceRow: Decodable {
        enum CodingKeys: String, CodingKey {
            case groupID = "group_id"
            case connectionID = "connection_id"
        }

        let groupID: UUID
        let connectionID: UUID
        let reference: ManagedInferenceCredentialStore.Reference

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            groupID = try fields.decode(UUID.self, forKey: .groupID)
            connectionID = try fields.decode(UUID.self, forKey: .connectionID)
            reference = try .init(from: decoder)
        }
    }

    static func verifyInferenceVersion(
        _ versionID: UUID, protected: ProtectedVersion, encryption: CredentialEncryption, on transaction: any Database
    ) async throws -> Evidence {
        do {
            let sql = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.inferenceConnections, .inferenceVersions])
            guard let row = try await sql.raw("""
                SELECT connection.group_id, version.connection_id, version.secret_resource, CAST(version.secret_version AS BIGINT) AS secret_version,
                    version.aws_secret_version, version.aws_secret_arn
                FROM public.inference_credential_versions AS version
                JOIN public.inference_connections AS connection ON connection.id = version.connection_id
                WHERE version.id = \(bind: versionID) AND version.state IN ('confirmed', 'active', 'retired', 'orphan')
                    AND (version.secret_version IS NULL OR (version.secret_version BETWEEN 1 AND 9223372036854775807
                        AND version.secret_version = pg_catalog.trunc(version.secret_version)))
                """)
                .first(decoding: InferenceRow.self) else { throw Failure.unavailable }
            return try verifyInferenceEnvelope(
                protected,
                expected: row.reference,
                context: .init(groupID: row.groupID, connectionID: row.connectionID, credentialRevision: versionID),
                encryption: encryption
            )
        } catch {
            throw Failure.unavailable
        }
    }

    static func verifyPlatformVersion(
        _ versionID: UUID, protected: ProtectedVersion, encryption: CredentialEncryption, on transaction: any Database
    ) async throws -> Evidence {
        do {
            let sql = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.integrationCredentials, .integrationVersions])
            // As in PlatformCredentialRotation.versionReceipt, the predecessor and replacement share the activation audit.
            let rows = try await sql.raw("""
                SELECT credential.id AS credential_id, credential.adapter, credential.target, credential.target_revision,
                    credential.operation, version.secret_resource, version.secret_version, version.secret_arn,
                    version.key_id, version.credential_mac, predecessor.id AS predecessor_id
                FROM public.integration_credential_versions AS version
                JOIN public.integration_credentials AS credential ON credential.id = version.credential_id
                LEFT JOIN public.integration_credential_versions AS predecessor ON predecessor.credential_id = version.credential_id
                    AND predecessor.retirement_audit_id = version.activation_audit_id
                WHERE version.id = \(bind: versionID) AND credential.owner_group_id IS NULL AND version.state IN ('active', 'retired')
                LIMIT 2
                """)
                .all()
            guard rows.count == 1, let row = rows.first else { throw Failure.unavailable }
            let binding = try PlatformCredentialRotation.Binding(
                credentialID: row.decode(column: "credential_id", as: UUID.self), versionID: versionID, target: platformTarget(row)
            )
            let reference = try ManagedCredentialVault.Reference(
                resource: row.decode(column: "secret_resource", as: String.self),
                version: row.decode(column: "secret_version", as: String.self),
                secretARN: row.decode(column: "secret_arn", as: String?.self)
            )
            let tag = try CredentialEncryption.RequestTag(
                keyID: row.decode(column: "key_id", as: String.self), code: row.decode(column: "credential_mac", as: Data.self)
            )
            return try verifyPlatformEnvelope(
                protected,
                expected: reference,
                binding: binding,
                request: (tag, row.decode(column: "predecessor_id", as: UUID?.self)),
                encryption: encryption
            )
        } catch {
            throw Failure.unavailable
        }
    }

    private static func platformTarget(_ row: any SQLRow) throws -> IntegrationCredentialRepository.Target {
        let offered = try row.decode(column: "target_revision", as: String.self)
        let parts = offered.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let generation = Int64(parts[0]) else { throw Failure.unavailable }
        let route = try InferenceConnectionService.ReviewedCredentialRoute(
            id: row.decode(column: "target", as: String.self), generation: generation, evidenceSHA256: String(parts[1])
        )
        let target = try route.target()
        guard try target.adapter.utf8.elementsEqual(row.decode(column: "adapter", as: String.self).utf8),
              target.revision.utf8.elementsEqual(offered.utf8),
              try target.operation.utf8.elementsEqual(row.decode(column: "operation", as: String.self).utf8) else { throw Failure.unavailable }
        return target
    }

    // These internal helpers take the recovered, native bindings rather than reconstructing authenticated data.
    static func verifyInferenceEnvelope(
        _ protected: ProtectedVersion,
        expected: ManagedInferenceCredentialStore.Reference,
        context: ManagedInferenceCredentialStore.Context,
        encryption: CredentialEncryption
    ) throws -> Evidence {
        let reference: ManagedCredentialVault.Reference
        if let receipt = expected.awsReceipt, expected.version == nil {
            reference = .init(resource: expected.resource, version: receipt.version, secretARN: receipt.arn)
            try requireAWSName(reference, suffix: "-\(context.groupID.uuidString.lowercased())-\(context.connectionID.uuidString.lowercased())") {
                try AWSTeamCredentialVault.secretName(namespace: $0, groupID: context.groupID, connectionID: context.connectionID)
            }
        } else if let version = expected.version, expected.awsReceipt == nil {
            reference = .init(resource: expected.resource, version: String(version))
        } else {
            throw Failure.unavailable
        }
        try authenticate(
            protected,
            expected: (reference, context.credentialRevision),
            encryption: encryption,
            authenticatedData: context.authenticatedData(keyID:)
        ) { _ in }
        return .init(authenticatedVersions: 1)
    }

    static func verifyPlatformEnvelope(
        _ protected: ProtectedVersion,
        expected: ManagedCredentialVault.Reference,
        binding: PlatformCredentialRotation.Binding,
        request: (tag: CredentialEncryption.RequestTag, predecessor: UUID?),
        encryption: CredentialEncryption
    ) throws -> Evidence {
        if expected.resource.hasPrefix("aws-secrets-manager/") {
            try requireAWSName(expected, suffix: "-\(binding.credentialID.uuidString.lowercased())") {
                try InferenceServingConfiguration.AWSSecretTarget.platformSecretName(namespace: $0, credentialID: binding.credentialID)
            }
        }
        try authenticate(protected, expected: (expected, binding.versionID), encryption: encryption) { keyID in
            guard keyID.utf8.elementsEqual(request.tag.keyID.utf8) else { throw Failure.unavailable }
            return try binding.authenticatedData(resource: expected.resource, keyID: keyID)
        } validate: { credential in
            guard try encryption.matchesRequest(
                request.tag,
                credential: credential,
                binding: binding.requestBinding(resource: expected.resource, expectedVersionID: request.predecessor)
            ) else { throw Failure.unavailable }
        }
        return .init(authenticatedVersions: 1)
    }

    private static func authenticate(
        _ protected: ProtectedVersion,
        expected: (reference: ManagedCredentialVault.Reference, revision: UUID),
        encryption: CredentialEncryption,
        authenticatedData: (String) throws -> Data,
        validate: (Data) throws -> Void
    ) throws {
        let reference = expected.reference
        guard protected.reference == reference, (1...100_000).contains(protected.envelope.count) else { throw Failure.unavailable }
        if reference.resource.hasPrefix("aws-secrets-manager/") {
            guard reference.version.utf8.elementsEqual(expected.revision.uuidString.lowercased().utf8),
                  let arn = reference.secretARN, validAWSReference(reference, arn: arn) else { throw Failure.unavailable }
        } else {
            guard reference.secretARN == nil, validGoogleResource(reference.resource),
                  let version = Int64(reference.version), version > 0, String(version) == reference.version else { throw Failure.unavailable }
        }
        do {
            let envelope = try JSONDecoder().decode(CredentialEncryption.Envelope.self, from: protected.envelope)
            let credential = try encryption.open(envelope, authenticatedData: authenticatedData)
            guard ManagedInferenceCredentialStore.isValidCredential(credential) else { throw Failure.unavailable }
            try validate(credential)
        } catch {
            throw Failure.unavailable
        }
    }

    private static func requireAWSName(
        _ reference: ManagedCredentialVault.Reference, suffix: String, expectedName: (String) throws -> String
    ) throws {
        let fields = reference.resource.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "aws-secrets-manager", fields[2].hasSuffix(suffix),
              let name = try? expectedName(String(fields[2].dropLast(suffix.count))), name.utf8.elementsEqual(fields[2].utf8) else {
            throw Failure.unavailable
        }
    }

    private static func validAWSReference(_ reference: ManagedCredentialVault.Reference, arn: String) -> Bool {
        let resource = reference.resource.split(separator: "/", omittingEmptySubsequences: false)
        let arnFields = arn.split(separator: ":", omittingEmptySubsequences: false)
        guard resource.count == 3, arnFields.count == 7,
              let secret = try? ManagedCredentialVault.AWSSecret(
                region: String(resource[1]), name: String(resource[2]), accountID: String(arnFields[4])
              ) else { return false }
        return secret.resource.name.utf8.elementsEqual(reference.resource.utf8) && secret.ownsARN(arn)
    }

    private static func validGoogleResource(_ value: String) -> Bool {
        let fields = value.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 4, let project = UInt64(fields[1]),
              let resource = try? ManagedCredentialVault.Resource(projectNumber: project, secretID: String(fields[3])) else { return false }
        return resource.name.utf8.elementsEqual(value.utf8)
    }
}
