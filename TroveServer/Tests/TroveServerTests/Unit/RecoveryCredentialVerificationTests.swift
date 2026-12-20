// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import Testing
@testable import TroveServer


struct RecoveryCredentialVerificationTests {
    private typealias Verifier = RecoveryCredentialVerification

    @Test
    func inferenceProofRequiresHistoricalKeyAndExactOwnerRevisionAndReference() throws {
        let originalKey = SymmetricKey(size: .bits256)
        let nextKey = SymmetricKey(size: .bits256)
        let original = try CredentialEncryption(currentKeyID: "first", keys: ["first": originalKey])
        let rotated = try CredentialEncryption(currentKeyID: "next", keys: ["first": originalKey, "next": nextKey])
        let missing = try CredentialEncryption(currentKeyID: "next", keys: ["next": nextKey])
        let context = ManagedInferenceCredentialStore.Context(groupID: UUID(), connectionID: UUID(), credentialRevision: UUID())
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "recovery-fixture").name
        let expected = ManagedInferenceCredentialStore.Reference(resource: resource, version: 7)
        let reference = ManagedCredentialVault.Reference(resource: resource, version: "7")
        let envelope = try original.seal(Data("synthetic-fixture".utf8), authenticatedData: context.authenticatedData(keyID:))
        let protected = try Verifier.ProtectedVersion(reference: reference, envelope: JSONEncoder().encode(envelope))
        #expect(try Verifier.verifyInferenceEnvelope(protected, expected: expected, context: context, encryption: rotated).authenticatedVersions == 1)
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyInferenceEnvelope(protected, expected: expected, context: context, encryption: missing)
        }
        for wrong in [
            ManagedInferenceCredentialStore.Context(
                groupID: UUID(), connectionID: context.connectionID, credentialRevision: context.credentialRevision
            ),
            .init(groupID: context.groupID, connectionID: UUID(), credentialRevision: context.credentialRevision),
            .init(groupID: context.groupID, connectionID: context.connectionID, credentialRevision: UUID())
        ] {
            #expect(throws: Verifier.Failure.unavailable) {
                try Verifier.verifyInferenceEnvelope(protected, expected: expected, context: wrong, encryption: rotated)
            }
        }
        for wrong in [
            ManagedInferenceCredentialStore.Reference(resource: resource, version: 8),
            .init(resource: resource + "-other", version: 7)
        ] {
            #expect(throws: Verifier.Failure.unavailable) {
                try Verifier.verifyInferenceEnvelope(protected, expected: wrong, context: context, encryption: rotated)
            }
        }
        let invalid = try original.seal(Data("invalid credential".utf8), authenticatedData: context.authenticatedData(keyID:))
        let invalidVersion = try Verifier.ProtectedVersion(reference: reference, envelope: JSONEncoder().encode(invalid))
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyInferenceEnvelope(invalidVersion, expected: expected, context: context, encryption: rotated)
        }
        var ciphertext = envelope.ciphertext
        ciphertext[12] ^= 1
        let tampered = CredentialEncryption.Envelope(keyID: envelope.keyID, ciphertext: ciphertext)
        let tamperedVersion = try Verifier.ProtectedVersion(reference: reference, envelope: JSONEncoder().encode(tampered))
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyInferenceEnvelope(tamperedVersion, expected: expected, context: context, encryption: rotated)
        }
    }

    @Test
    func platformProofRequiresNativeTargetAndOriginalRequestTagAcrossRotation() throws {
        let first = SymmetricKey(size: .bits256)
        let original = try CredentialEncryption(currentKeyID: "first", keys: ["first": first])
        let rotated = try CredentialEncryption(currentKeyID: "next", keys: ["first": first, "next": SymmetricKey(size: .bits256)])
        let route = InferenceConnectionService.ReviewedCredentialRoute(
            id: "fixture", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
        )
        let target = try route.target()
        let binding = PlatformCredentialRotation.Binding(credentialID: UUID(), versionID: UUID(), target: target)
        let name = try InferenceServingConfiguration.AWSSecretTarget.platformSecretName(
            namespace: "fixture-platform", credentialID: binding.credentialID
        )
        let secret = try ManagedCredentialVault.AWSSecret(region: "us-west-2", name: name, accountID: "111122223333")
        let resource = secret.resource.name
        let reference = ManagedCredentialVault.Reference(
            resource: resource,
            version: binding.versionID.uuidString.lowercased(),
            secretARN: "arn:aws:secretsmanager:us-west-2:111122223333:secret:\(name)-ABC123"
        )
        let predecessor = UUID()
        let credential = Data("synthetic-fixture".utf8)
        let envelope = try original.seal(credential) { keyID in try binding.authenticatedData(resource: resource, keyID: keyID) }
        let tag = try original.tagRequest(credential: credential, binding: binding.requestBinding(resource: resource, expectedVersionID: predecessor))
        let protected = try Verifier.ProtectedVersion(reference: reference, envelope: JSONEncoder().encode(envelope))
        let result = try Verifier.verifyPlatformEnvelope(
            protected, expected: reference, binding: binding, request: (tag, predecessor), encryption: rotated
        )
        #expect(result.authenticatedVersions == 1)
        let wrongTarget = IntegrationCredentialRepository.Target(
            adapter: target.adapter, target: target.target, revision: "changed", operation: target.operation
        )
        let wrongBinding = PlatformCredentialRotation.Binding(credentialID: binding.credentialID, versionID: binding.versionID, target: wrongTarget)
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyPlatformEnvelope(
                protected, expected: reference, binding: wrongBinding, request: (tag, predecessor), encryption: rotated
            )
        }
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyPlatformEnvelope(protected, expected: reference, binding: binding, request: (tag, UUID()), encryption: rotated)
        }
        let wrongReference = ManagedCredentialVault.Reference(resource: resource, version: reference.version, secretARN: "arn:other-fixture")
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyPlatformEnvelope(
                protected, expected: wrongReference, binding: binding, request: (tag, predecessor), encryption: rotated
            )
        }
        let badTag = CredentialEncryption.RequestTag(keyID: tag.keyID, code: Data(repeating: 0, count: 32))
        #expect(throws: Verifier.Failure.unavailable) {
            try Verifier.verifyPlatformEnvelope(protected, expected: reference, binding: binding, request: (badTag, predecessor), encryption: rotated)
        }
    }
}
