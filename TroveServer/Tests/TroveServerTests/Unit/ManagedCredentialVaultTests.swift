// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import Synchronization
import Testing
@testable import TroveServer


struct ManagedCredentialVaultTests {
    private enum Event: Sendable, Equatable {
        case prepared, authorized, started, released, response, cancelled
    }

    private enum Outcome: CaseIterable, Sendable {
        case allowed, denied, cancelledBeforeSubmit, deniedAfterSubmit, cancelledAfterSubmit
    }

    private final class Trace: Sendable {
        let events = Mutex<[Event]>([])
    }

    private struct Fixture: Sendable {
        let vault: ManagedCredentialVault
        let trace: Trace
        let reference: ManagedCredentialVault.Reference
    }

    private static func fixture() throws -> Fixture {
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "fixture")
        let sealed = try encryption.seal(Data("synthetic-secret".utf8), authenticatedData: Self.ownerBinding)
        let encoded = try JSONEncoder().encode(sealed)
        let trace = Trace()
        let reference = ManagedCredentialVault.Reference(resource: resource.name, version: "1")
        let vault = ManagedCredentialVault(resource: resource, encryption: encryption) { _, _, _ in
            throw ManagedCredentialVault.Failure.unavailable
        } prepareRead: { requested in
            #expect(requested == reference)
            trace.events.withLock { $0.append(.prepared) }
            return {
                trace.events.withLock { $0.append(.started) }
                return .init(response: {
                    trace.events.withLock { $0.append(.response) }
                    return encoded
                }, cancel: {
                    trace.events.withLock { $0.append(.cancelled) }
                })
            }
        }
        return Fixture(vault: vault, trace: trace, reference: reference)
    }

    private static func ownerBinding(_ key: String) -> Data {
        Data("synthetic-owner:\(key)".utf8)
    }

    @Test
    func readAuthenticatesTheOwnersBinding() async throws {
        let fixture = try Self.fixture()
        let secret = try await fixture.vault.access(fixture.reference, authenticatedData: Self.ownerBinding, authorize: { submit in try submit() })
        #expect(secret == Data("synthetic-secret".utf8))
        await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
            try await fixture.vault.access(fixture.reference, authenticatedData: { Data("different-owner:\($0)".utf8) }, authorize: { submit in try submit() })
        }
    }

    @Test(arguments: Outcome.allCases)
    private func readsSubmitInsideTheGateAndNeverReleaseAfterRefusal(_ outcome: Outcome) async throws {
        let fixture = try Self.fixture()
        let read = Task {
            try await fixture.vault.access(fixture.reference, authenticatedData: Self.ownerBinding) { submit in
                guard outcome != .denied else { throw ManagedCredentialVault.Failure.unavailable }
                fixture.trace.events.withLock { $0.append(.authorized) }
                if outcome == .cancelledBeforeSubmit {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                try submit()
                if outcome == .cancelledAfterSubmit {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                guard outcome != .deniedAfterSubmit else { throw ManagedCredentialVault.Failure.unavailable }
                fixture.trace.events.withLock { $0.append(.released) }
            }
        }
        let expected: [Event]
        switch outcome {
        case .allowed:
            #expect(try await read.value == Data("synthetic-secret".utf8))
            expected = [.prepared, .authorized, .started, .released, .response]
        case .denied:
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await read.value }
            expected = [.prepared]
        case .cancelledBeforeSubmit:
            await #expect(throws: CancellationError.self) { try await read.value }
            expected = [.prepared, .authorized]
        case .deniedAfterSubmit:
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await read.value }
            expected = [.prepared, .authorized, .started, .cancelled]
        case .cancelledAfterSubmit:
            await #expect(throws: CancellationError.self) { try await read.value }
            expected = [.prepared, .authorized, .started, .cancelled, .released]
        }
        #expect(fixture.trace.events.withLock { $0 } == expected)
    }
}
