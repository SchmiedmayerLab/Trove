// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
@testable import TroveServer
import Vapor


extension InferenceServingConfigurationTests {
    private enum HandoffEvent: Sendable, Equatable {
        case prepared, authorized, started, released, response, cancelled
    }

    private enum WriteOutcome: CaseIterable, Sendable {
        case allowed, refused, cancelledBeforeStart, cancelledAfterStart, wrongResource, noncanonicalVersion, disabledVersion

        var receipt: Data {
            let resource = self == .wrongResource ? "other-platform" : "shared-platform"
            let version = self == .noncanonicalVersion ? "07" : "7"
            let state = self == .disabledVersion ? "DISABLED" : "ENABLED"
            return Data(#"{"name":"projects/2/secrets/\#(resource)/versions/\#(version)","state":"\#(state)"}"#.utf8)
        }
    }

    private final class HandoffTrace: Sendable {
        private let events = Mutex<[HandoffEvent]>([])

        var observed: [HandoffEvent] {
            events.withLock { $0 }
        }

        func record(_ event: HandoffEvent) {
            events.withLock { $0.append(event) }
        }
    }

    private static func withPlatformVault(
        _ configuration: InferenceServingConfiguration,
        transport: @escaping ManagedInferenceCredentialStore.PrepareTransport,
        run: (ManagedCredentialVault) async throws -> Void
    ) async throws {
        let route = try #require(configuration.routes.first)
        let app = try await TestApp.makeApplication()
        do {
            let registration = try route.registration(
                encryption: configuration.encryption,
                transport: transport,
                hostedClient: HostedAuthoringTransport.makeClient(application: app)
            )
            let factory = try #require(registration.platformCredentialVault)
            try await run(factory(UUID()))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private static func platformBinding(_ keyID: String) -> Data {
        Data("platform-fixture:\(keyID)".utf8)
    }

    private static func requireUnpreparedReadRefusals(_ vault: ManagedCredentialVault) async throws {
        let configuration = try Self.platformFixtureConfiguration()
        let route = try #require(configuration.routes.first)
        let teamResource = try #require(route.credentialResources().values.first).name
        let references: [ManagedCredentialVault.Reference] = [
            .init(resource: teamResource, version: "7"), .init(resource: vault.resource.name, version: "07")
        ]
        for reference in references {
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                try await vault.access(reference, authenticatedData: Self.platformBinding) { _ in
                    Issue.record("A mismatched resource or noncanonical version reached authorization")
                }
            }
        }
    }

    private static func verifyWrite(
        _ outcome: WriteOutcome, write: Task<ManagedCredentialVault.Reference, any Error>, trace: HandoffTrace, resource: String
    ) async throws {
        let expected: [HandoffEvent]
        switch outcome {
        case .allowed:
            let reference = try await write.value
            #expect(reference == .init(resource: resource, version: "7"))
            expected = [.prepared, .authorized, .started, .released, .response]
        case .refused:
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await write.value }
            expected = [.prepared]
        case .cancelledBeforeStart:
            await #expect(throws: CancellationError.self) { try await write.value }
            expected = [.prepared, .authorized]
        case .cancelledAfterStart:
            await #expect(throws: CancellationError.self) { try await write.value }
            expected = [.prepared, .authorized, .started, .cancelled, .released]
        case .wrongResource, .noncanonicalVersion, .disabledVersion:
            await #expect(throws: ManagedCredentialVault.Failure.writeUnconfirmed) { try await write.value }
            expected = [.prepared, .authorized, .started, .released, .response, .cancelled]
        }
        #expect(trace.observed == expected)
    }

    @Test(arguments: [true, false])
    func platformVaultReadsOnlyTheConfiguredResourceAndExactVersion(exact: Bool) async throws {
        let configuration = try Self.platformFixtureConfiguration()
        let trace = HandoffTrace()
        let key = Data("synthetic-platform-fixture".utf8)
        let sealed = try configuration.encryption.seal(key, authenticatedData: Self.platformBinding)
        let payload = try JSONEncoder().encode(sealed).base64EncodedString()
        let version = exact ? "7" : "8"
        let name = "projects/2/secrets/shared-platform/versions/\(version)"
        try await Self.withPlatformVault(configuration, transport: { method, url, body in
            #expect(method == .get)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/projects/2/secrets/shared-platform/versions/7:access")
            #expect(body == nil)
            trace.record(.prepared)
            return .read {
                trace.record(.started)
                return .init(response: {
                    trace.record(.response)
                    return Data(#"{"name":"\#(name)","payload":{"data":"\#(payload)"}}"#.utf8)
                }, cancel: { trace.record(.cancelled) })
            }
        }) { vault in
            try await Self.requireUnpreparedReadRefusals(vault)
            let reference = ManagedCredentialVault.Reference(resource: vault.resource.name, version: "7")
            let authorize: ManagedCredentialVault.Authorization = { submit in
                trace.record(.authorized)
                try submit()
                trace.record(.released)
            }
            if exact {
                let bytes = try await vault.access(reference, authenticatedData: Self.platformBinding, authorize: authorize)
                #expect(bytes == key)
            } else {
                await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                    try await vault.access(reference, authenticatedData: Self.platformBinding, authorize: authorize)
                }
            }
            let expected: [HandoffEvent] = [.prepared, .authorized, .started, .released, .response]
            #expect(trace.observed == (exact ? expected : expected + [.cancelled]))
        }
    }

    @Test(arguments: WriteOutcome.allCases)
    private func platformWriteStartsInsideAuthorizationAndUsesExactEvidence(_ outcome: WriteOutcome) async throws {
        let configuration = try Self.platformFixtureConfiguration()
        let trace = HandoffTrace()
        try await Self.withPlatformVault(configuration, transport: { method, url, body in
            #expect(method == .post)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/projects/2/secrets/shared-platform:addVersion")
            #expect(body?.isEmpty == false)
            trace.record(.prepared)
            return .write {
                trace.record(.started)
                return .init(response: {
                    trace.record(.response)
                    return outcome.receipt
                }, cancel: { trace.record(.cancelled) })
            }
        }) { vault in
            let credential = Data("synthetic-platform-fixture".utf8)
            let start = try await vault.prepareAdd(credential, attemptID: UUID(), authenticatedData: Self.platformBinding)
            #expect(trace.observed == [.prepared])
            let write = Task {
                try await ManagedCredentialVault.dispatch(start) { submit in
                    guard outcome != .refused else { throw ManagedCredentialVault.Failure.unavailable }
                    trace.record(.authorized)
                    if outcome == .cancelledBeforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                    try submit()
                    if outcome == .cancelledAfterStart { withUnsafeCurrentTask { $0?.cancel() } }
                    trace.record(.released)
                }
            }
            try await Self.verifyWrite(outcome, write: write, trace: trace, resource: vault.resource.name)
        }
    }
}
