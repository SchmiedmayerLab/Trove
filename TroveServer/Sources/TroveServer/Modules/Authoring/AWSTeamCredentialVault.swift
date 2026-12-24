// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// An AWS secret dedicated to one team connection.
struct AWSTeamCredentialVault: Sendable {
    typealias Context = ManagedInferenceCredentialStore.Context
    private typealias Failure = ManagedCredentialVault.Failure

    struct Receipt: Sendable, Equatable {
        let arn: String
        let version: String

        init(arn: String, version: String) {
            self.arn = arn
            self.version = version
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.arn.utf8.elementsEqual(rhs.arn.utf8) && lhs.version.utf8.elementsEqual(rhs.version.utf8)
        }
    }

    private let secret: ManagedCredentialVault.AWSSecret
    private let vault: ManagedCredentialVault
    private let groupID: UUID
    private let connectionID: UUID

    var resource: String { secret.resource.name }

    init(
        secret: ManagedCredentialVault.AWSSecret, vault: ManagedCredentialVault, namespace: String, groupID: UUID, connectionID: UUID
    ) throws {
        let expectedName = try Self.secretName(namespace: namespace, groupID: groupID, connectionID: connectionID)
        guard secret.name == expectedName, secret.resource.name == vault.resource.name else { throw Failure.invalidConfiguration }
        self.secret = secret
        self.vault = vault
        self.groupID = groupID
        self.connectionID = connectionID
    }

    static func isValidNamespace(_ namespace: String) -> Bool {
        ManagedCredentialVault.Resource.validAWSSegment(namespace) && namespace.hasSuffix("-team")
            && namespace.utf8.first != 45 && namespace.utf8.count <= 22
    }

    static func secretName(namespace: String, groupID: UUID, connectionID: UUID) throws -> String {
        guard isValidNamespace(namespace) else { throw Failure.invalidConfiguration }
        return [namespace, groupID.uuidString.lowercased(), connectionID.uuidString.lowercased()].joined(separator: "-")
    }

    func ownsARN(_ arn: String) -> Bool {
        secret.ownsARN(arn)
    }

    /// The reservation supplies its exact ARN when custody has already been established.
    func prepareAdd(_ credential: Data, context: Context, ownedARN: String?) async throws -> ManagedCredentialVault.Start<Receipt> {
        guard context.groupID == groupID, context.connectionID == connectionID,
              ownedARN.map(ownsARN) != false else { throw Failure.unavailable }
        let start = try await vault.prepareAdd(
            credential,
            attemptID: context.credentialRevision,
            ownedSecretARN: ownedARN,
            authenticatedData: context.authenticatedData(keyID:)
        )
        return {
            let pending = try start()
            return .init(response: {
                let reference = try await pending.response()
                guard let arn = reference.secretARN, ownsARN(arn),
                      ownedARN == nil || ManagedCredentialVault.Reference.sameARN(arn, ownedARN),
                      reference.version.utf8.elementsEqual(context.credentialRevision.uuidString.lowercased().utf8) else {
                    throw Failure.writeUnconfirmed
                }
                return Receipt(arn: arn, version: reference.version)
            }, cancel: pending.cancel)
        }
    }

    func access(_ receipt: Receipt, context: Context, authorize: ManagedCredentialVault.Authorization) async throws -> Data {
        guard context.groupID == groupID, context.connectionID == connectionID, ownsARN(receipt.arn),
              receipt.version.utf8.elementsEqual(context.credentialRevision.uuidString.lowercased().utf8) else {
            throw Failure.unavailable
        }
        return try await vault.access(
            .init(resource: resource, version: receipt.version, secretARN: receipt.arn),
            authenticatedData: context.authenticatedData(keyID:),
            validate: { credential in
                guard ManagedInferenceCredentialStore.isValidCredential(credential) else { throw Failure.unavailable }
            },
            authorize: authorize
        )
    }
}
