// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct CertificatePublisherKubernetesTests {
    private typealias Fixture = CertificatePublisherTests.Fixture
    private typealias Store = CertificatePublisherTests.Store

    private actor API {
        enum Fault: CaseIterable {
            case none
            case wrongCluster
            case wrongUID
            case wrongGeneration
            case missing
            case malformed
            case invalidData
            case immutable
            case wrongName
            case staleRegistration
            case conflict
            case replaced
            case lostAcknowledgement
        }

        struct LostAcknowledgement: Error {}

        private let binding = CertificatePublisherTests.binding
        private var bootstrap: CertificateServingRegistration.Bootstrap
        private var state: ServingCertificateSnapshot
        private var fault: Fault
        var patches = 0
        var attempts = 0

        init(bootstrap: CertificateServingRegistration.Bootstrap, initial: ServingCertificateSnapshot? = nil, fault: Fault = .none) {
            self.bootstrap = bootstrap
            self.fault = fault
            let binding = CertificatePublisherTests.binding
            state = initial ?? .init(binding: binding, uid: binding.servingSecretUID, resourceVersion: "1", content: .empty)
        }

        func registration() -> CertificateServingRegistration {
            if fault == .staleRegistration {
                let stale = CertificateServingBinding(
                    site: binding.site,
                    generation: "other-generation",
                    clusterUID: binding.clusterUID,
                    servingSecretUID: binding.servingSecretUID,
                    namespace: binding.namespace,
                    secretName: binding.secretName
                )
                return .init(binding: stale, bootstrap: bootstrap)
            }
            return .init(binding: binding, bootstrap: bootstrap)
        }

        func setBootstrap(_ value: CertificateServingRegistration.Bootstrap) {
            bootstrap = value
        }

        func setFault(_ value: Fault) {
            fault = value
        }

        func send(_ request: KubernetesCertificateRequest) throws -> Data {
            switch request {
            case .cluster:
                return try JSONSerialization.data(withJSONObject: [
                    "apiVersion": "v1", "kind": "Namespace",
                    "metadata": ["name": "kube-system", "uid": fault == .wrongCluster ? "other" : binding.clusterUID, "resourceVersion": "1"]
                ])
            case .serving:
                return try secret()
            case .patch(let body):
                return try patch(body)
            }
        }

        private func secret() throws -> Data {
            if fault == .missing { throw CertificatePublisher.Failure.conflict }
            if fault == .malformed {
                return Data("{}".utf8)
            }
            let generation = fault == .wrongGeneration ? "other" : state.binding.generation
            var annotations = [KubernetesCertificateServingTarget.generationAnnotation: generation]
            if let version = state.version {
                annotations[KubernetesCertificateServingTarget.versionAnnotation] = version
            }
            var data = ["tls.crt": "", "tls.key": ""]
            if let pair = state.pair {
                data = ["tls.crt": Data(pair.chain.utf8).base64EncodedString(), "tls.key": Data(pair.key.utf8).base64EncodedString()]
            }
            if fault == .invalidData {
                data["tls.key"] = "broken"
            }
            return try JSONSerialization.data(withJSONObject: [
                "apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/tls", "immutable": fault == .immutable,
                "metadata": [
                    "name": fault == .wrongName ? "wrong" : binding.secretName,
                    "namespace": binding.namespace,
                    "uid": fault == .wrongUID ? "other-object" : state.uid,
                    "resourceVersion": state.resourceVersion,
                    "annotations": annotations
                ],
                "data": data
            ])
        }

        private func patch(_ body: Data) throws -> Data {
            attempts += 1
            let ops = try JSONDecoder().decode([KubernetesCertificateServingTarget.PatchOperation].self, from: body)
            let generationPath = "/metadata/annotations/trove.schmiedmayerlab.org~1tls-generation"
            let versionPath = "/metadata/annotations/trove.schmiedmayerlab.org~1tls-version"
            let tests = [
                KubernetesCertificateServingTarget.PatchOperation(operation: "test", path: "/metadata/uid", value: state.uid),
                .init(operation: "test", path: "/metadata/resourceVersion", value: state.resourceVersion),
                .init(operation: "test", path: generationPath, value: binding.generation)
            ]
            guard ops.count == 6, Array(ops.prefix(3)) == tests,
                  ops[3].operation == "replace", ops[3].path == "/data/tls.crt",
                  ops[4].operation == "replace", ops[4].path == "/data/tls.key",
                  ops[5].operation == "add", ops[5].path == versionPath,
                  let chain = Data(base64Encoded: ops[3].value), let key = Data(base64Encoded: ops[4].value) else {
                throw CertificatePublisher.Failure.conflict
            }
            if fault == .replaced {
                // A replacement object has a different UID even if the registered name is unchanged.
                state = .init(binding: state.binding, uid: "replacement", resourceVersion: "replacement", content: .empty)
                throw CertificatePublisher.Failure.conflict
            }
            if fault == .conflict {
                // Simulate another resource update between the GET and atomic PATCH.
                state = .init(binding: state.binding, uid: state.uid, resourceVersion: "concurrent", content: state.content)
                throw CertificatePublisher.Failure.conflict
            }
            patches += 1
            state = .init(
                binding: binding,
                uid: state.uid,
                resourceVersion: "patched-\(patches)",
                version: ops[5].value,
                pair: .init(chain: String(decoding: chain, as: UTF8.self), key: String(decoding: key, as: UTF8.self))
            )
            if fault == .lostAcknowledgement {
                fault = .none
                throw LostAcknowledgement()
            }
            return try secret()
        }
    }

    private static func adapter(_ fixture: Fixture, store: Store, api: API) -> CertificatePublisherCommand.Adapter {
        let binding = CertificatePublisherTests.binding
        let target = KubernetesCertificateServingTarget(
            binding: binding,
            store: store,
            registration: { await api.registration() },
            request: { try await api.send($0) }
        )
        return .init(binding: binding, store: store, target: target, roots: fixture.roots)
    }

    @Test
    func bindingMismatchesAndMalformedResponsesFailBeforePatch() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        for fault in [
            API.Fault.wrongCluster, .wrongUID, .wrongGeneration, .missing, .malformed,
            .invalidData, .immutable, .wrongName, .staleRegistration
        ] {
            let api = API(bootstrap: .empty, fault: fault)
            let adapter = Self.adapter(fixture, store: store, api: api)
            await #expect(throws: (any Error).self) {
                _ = try await CertificatePublisherCommand.reconcile(mode: .restore(CertificatePublisherTests.original), adapter: adapter, issued: {
                    throw CertificatePublisher.Failure.invalidIdentity
                })
            }
            #expect(await api.attempts == 0)
        }
        #expect(await store.promotions == 0)
    }
}


extension CertificatePublisherKubernetesTests {
    @Test
    func registeredEmptyBootstrapAndRepeatedPublication() async throws {
        let fixture = try Fixture()
        let store = Store()
        let api = API(bootstrap: .empty, fault: .lostAcknowledgement)
        let adapter = Self.adapter(fixture, store: store, api: api)
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: adapter, issued: { fixture.old })
        }
        #expect(await store.stages == 0)
        let mode = CertificatePublisherCommand.Mode.publication(.firstUse)
        let first = try await CertificatePublisherCommand.reconcile(mode: mode, adapter: adapter, issued: { fixture.old })
        let retry = try await CertificatePublisherCommand.reconcile(mode: mode, adapter: adapter, issued: { fixture.old })
        #expect(first == retry)
        #expect(await api.patches == 1)
        #expect(await store.promotions == 1)
        await api.setBootstrap(.ready)
        // The next worker independently pins the ready registration after provisioning finishes bootstrap.
        let readyAdapter = Self.adapter(fixture, store: store, api: api)
        let unchanged = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: readyAdapter, issued: { fixture.old })
        #expect(unchanged == first)
        let second = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: readyAdapter, issued: { fixture.new })
        #expect(second != first)
        #expect(await api.patches == 2)
        let snapshot = try await readyAdapter.target.snapshot(for: readyAdapter.binding)
        #expect(snapshot.version == second)
        let matches = snapshot.pair == fixture.new
        #expect(matches)
        #expect(snapshot.uid == adapter.binding.servingSecretUID)
        #expect(await store.current == second)
    }

    @Test
    func readyMarkerRejectsEmptyTargetAndNoImplicitBootstrap() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        let ready = API(bootstrap: .ready)
        let empty = API(bootstrap: .empty)
        let modes: [CertificatePublisherCommand.Mode] = [.automatic, .restore(CertificatePublisherTests.original), .publication(.firstUse)]
        for mode in modes {
            let adapter = Self.adapter(fixture, store: store, api: ready)
            await #expect(throws: (any Error).self) {
                _ = try await CertificatePublisherCommand.reconcile(mode: mode, adapter: adapter, issued: { fixture.new })
            }
        }
        let adapter = Self.adapter(fixture, store: store, api: empty)
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: adapter, issued: { fixture.new })
        }
        #expect(await ready.attempts == 0)
        #expect(await empty.attempts == 0)
        #expect(await store.promotions == 0)
    }

    @Test
    func restoresAfterConditionalPatchConflictOnlyToPinnedCurrent() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        let api = API(bootstrap: .empty, fault: .conflict)
        let adapter = Self.adapter(fixture, store: store, api: api)
        let original = CertificatePublisherTests.original
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await CertificatePublisherCommand.reconcile(mode: .restore(original), adapter: adapter, issued: { fixture.new })
        }
        #expect(await api.attempts == 1)
        #expect(await api.patches == 0)
        await api.setFault(.none)
        let restored = try await CertificatePublisherCommand.reconcile(mode: .restore(original), adapter: adapter, issued: {
            throw CertificatePublisher.Failure.invalidIdentity
        })
        #expect(restored == original)
        #expect(await api.patches == 1)
        #expect(await store.promotions == 0)
        let snapshot = try await adapter.target.snapshot(for: adapter.binding)
        #expect(snapshot.version == original)
        #expect(snapshot.uid == adapter.binding.servingSecretUID)
    }

    @Test
    func replacedTargetAndChangedRegistrationAreNeverRepairedByPublisher() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        let original = CertificatePublisherTests.original
        let api = API(bootstrap: .empty, fault: .replaced)
        let adapter = Self.adapter(fixture, store: store, api: api)
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await CertificatePublisherCommand.reconcile(mode: .restore(original), adapter: adapter, issued: { fixture.new })
        }
        await api.setFault(.none)
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await adapter.target.snapshot(for: adapter.binding)
        }
        #expect(await api.attempts == 1)
        #expect(await api.patches == 0)

        let registered = API(bootstrap: .empty)
        let other = Self.adapter(fixture, store: store, api: registered)
        _ = try await other.target.snapshot(for: other.binding)
        await registered.setFault(.staleRegistration)
        await #expect(throws: CertificatePublisher.Failure.conflict) {
            _ = try await other.target.snapshot(for: other.binding)
        }
        #expect(await registered.attempts == 0)
        #expect(await store.current == original)
    }

    @Test
    func automaticCompletesInterruptedHandoffBeforeReadingIssuance() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        await store.seedInterrupted(fixture.new, version: CertificatePublisherTests.other, created: Date())
        let api = API(bootstrap: .ready, initial: CertificatePublisherTests.serving(fixture.old))
        let adapter = Self.adapter(fixture, store: store, api: api)
        let recovered = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: adapter, issued: {
            throw CertificatePublisher.Failure.invalidIdentity
        })
        #expect(recovered == CertificatePublisherTests.other)
        #expect(await api.patches == 1)
        let unchanged = try await CertificatePublisherCommand.reconcile(mode: .automatic, adapter: adapter, issued: { fixture.new })
        #expect(unchanged == recovered)
        #expect(await api.patches == 1)
        #expect(await store.promotions == 0)
    }
}
