// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Fixed named resources, independently registered by provisioning on the retained certificate store.
struct KubernetesCertificateServingTarget: CertificateServingTarget {
    private struct Metadata: Decodable {
        let name: String
        let namespace: String?
        let uid: String
        let resourceVersion: String
        let deletionTimestamp: String?
        // Namespace metadata may omit annotations entirely.
        // swiftlint:disable:next discouraged_optional_collection
        let annotations: [String: String]?
    }

    private struct Namespace: Decodable {
        let apiVersion: String
        let kind: String
        let metadata: Metadata
    }

    private struct Secret: Decodable {
        let apiVersion: String
        let kind: String
        let metadata: Metadata
        let type: String
        // Kubernetes omits this optional wire field for mutable Secrets.
        // swiftlint:disable:next discouraged_optional_boolean
        let immutable: Bool?
        let data: [String: String]
    }

    struct PatchOperation: Codable, Sendable, Equatable {
        enum CodingKeys: String, CodingKey {
            case operation = "op"
            case path
            case value
        }

        let operation: String
        let path: String
        let value: String
    }

    private struct Active: Sendable {
        let registration: CertificateServingRegistration
        let snapshot: ServingCertificateSnapshot
    }

    static let generationAnnotation = "trove.schmiedmayerlab.org/tls-generation"
    static let versionAnnotation = "trove.schmiedmayerlab.org/tls-version"

    let binding: CertificateServingBinding
    let store: any CertificatePublicationStore
    let registration: @Sendable () async throws -> CertificateServingRegistration
    let request: @Sendable (KubernetesCertificateRequest) async throws -> Data

    static func patch(_ confirmed: CertificatePublisher.Confirmed, replacing before: ServingCertificateSnapshot) throws -> Data {
        // All tests and updates belong to one RFC 6902 patch. A changed UID or resourceVersion rejects the whole patch.
        let generationPath = "/metadata/annotations/" + generationAnnotation.replacingOccurrences(of: "/", with: "~1")
        let versionPath = "/metadata/annotations/" + versionAnnotation.replacingOccurrences(of: "/", with: "~1")
        let operations: [PatchOperation] = [
            .init(operation: "test", path: "/metadata/uid", value: before.uid),
            .init(operation: "test", path: "/metadata/resourceVersion", value: before.resourceVersion),
            .init(operation: "test", path: generationPath, value: before.binding.generation),
            .init(operation: "replace", path: "/data/tls.crt", value: Data(confirmed.pair.chain.utf8).base64EncodedString()),
            .init(operation: "replace", path: "/data/tls.key", value: Data(confirmed.pair.key.utf8).base64EncodedString()),
            .init(operation: "add", path: versionPath, value: confirmed.version)
        ]
        return try JSONEncoder().encode(operations)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ bytes: Data) throws -> T {
        guard !bytes.isEmpty, bytes.count <= KubernetesCertificateHTTPTransport.maximumBytes,
              let result = try? JSONDecoder().decode(type, from: bytes) else { throw CertificatePublisher.Failure.unconfirmed }
        return result
    }

    private static func cluster(_ bytes: Data, binding: CertificateServingBinding) throws {
        let namespace = try decode(Namespace.self, bytes)
        guard namespace.apiVersion == "v1", namespace.kind == "Namespace",
              namespace.metadata.name == "kube-system", namespace.metadata.namespace == nil,
              namespace.metadata.uid == binding.clusterUID, namespace.metadata.deletionTimestamp == nil,
              !namespace.metadata.resourceVersion.isEmpty else { throw CertificatePublisher.Failure.conflict }
    }

    private static func snapshot(_ bytes: Data, registration: CertificateServingRegistration) throws -> ServingCertificateSnapshot {
        let binding = registration.binding
        let secret = try decode(Secret.self, bytes)
        let metadata = secret.metadata
        guard secret.apiVersion == "v1", secret.kind == "Secret", secret.type == "kubernetes.io/tls", secret.immutable != true,
              metadata.name == binding.secretName, metadata.namespace == binding.namespace, metadata.uid == binding.servingSecretUID,
              metadata.deletionTimestamp == nil, !metadata.resourceVersion.isEmpty,
              metadata.annotations?[generationAnnotation] == binding.generation else { throw CertificatePublisher.Failure.conflict }
        guard Set(secret.data.keys) == ["tls.crt", "tls.key"], let chain = secret.data["tls.crt"], let key = secret.data["tls.key"] else {
            throw CertificatePublisher.Failure.invalidIdentity
        }
        let content: ServingCertificateSnapshot.Content
        if chain.isEmpty && key.isEmpty {
            guard registration.bootstrap == .empty, metadata.annotations?[versionAnnotation] == nil else {
                throw CertificatePublisher.Failure.conflict
            }
            content = .empty
        } else {
            guard let version = metadata.annotations?[versionAnnotation], CertificateHistory.validVersion(version) else {
                throw CertificatePublisher.Failure.conflict
            }
            content = .certificate(version: version, pair: try .init(chain: pem(chain), key: pem(key)))
        }
        return .init(binding: binding, uid: metadata.uid, resourceVersion: metadata.resourceVersion, content: content)
    }

    private static func pem(_ value: String) throws -> String {
        guard !value.isEmpty, let bytes = Data(base64Encoded: value), !bytes.isEmpty, bytes.count <= 65_536,
              bytes.base64EncodedString() == value, let pem = String(data: bytes, encoding: .utf8) else {
            throw CertificatePublisher.Failure.invalidIdentity
        }
        return pem
    }

    func verifyActive(_ binding: CertificateServingBinding) async throws -> CertificateServingAuthority {
        try await readActive(binding).registration.authority
    }

    func snapshot(for binding: CertificateServingBinding) async throws -> ServingCertificateSnapshot {
        try await readActive(binding).snapshot
    }

    func install(
        _ confirmed: CertificatePublisher.Confirmed, replacing before: ServingCertificateSnapshot, for binding: CertificateServingBinding
    ) async throws {
        guard confirmed.binding == binding, before.binding == binding else { throw CertificatePublisher.Failure.conflict }
        let active = try await readActive(binding)
        guard active.snapshot == before, active.registration.authority.matches(before) else { throw CertificatePublisher.Failure.conflict }

        let history = try await store.history()
        guard history.current == confirmed.version,
              try await store.read(version: confirmed.version, stage: CertificateHistory.currentLabel) == confirmed.pair else {
            throw CertificatePublisher.Failure.conflict
        }
        // Verify generation, cluster, target UID and prior resourceVersion again after the durable read.
        let latest = try await readActive(binding)
        guard latest.snapshot == before, latest.registration.authority.matches(before), confirmed.isCurrent else {
            throw CertificatePublisher.Failure.conflict
        }
        let patch = try Self.patch(confirmed, replacing: before)
        // The final registration read follows every Kubernetes lookup and patch preparation. Once a change
        // is observed, do not submit the patch, even when the registered object still matches the earlier read.
        let registered = try await registration()
        guard registered.binding == binding, registered.authority.matches(before), confirmed.isCurrent else {
            throw CertificatePublisher.Failure.conflict
        }
        let result = try await request(.patch(patch))
        let installed = try Self.snapshot(result, registration: registered)
        guard installed.matches(confirmed), installed.uid == before.uid, installed.resourceVersion != before.resourceVersion else {
            throw CertificatePublisher.Failure.unconfirmed
        }
    }

    private func readActive(_ expected: CertificateServingBinding) async throws -> Active {
        guard expected == binding, store.site == expected.site else { throw CertificatePublisher.Failure.invalidConfiguration }
        let registered = try await registration()
        guard registered.binding == expected else { throw CertificatePublisher.Failure.conflict }
        try Self.cluster(await request(.cluster), binding: expected)
        // The serving Secret contains key material. Recheck registration after the cluster lookup and before reading it.
        let latest = try await registration()
        guard latest.binding == expected else { throw CertificatePublisher.Failure.conflict }
        let current = try Self.snapshot(await request(.serving), registration: latest)
        guard latest.authority.matches(current) else { throw CertificatePublisher.Failure.conflict }
        return .init(registration: latest, snapshot: current)
    }
}
