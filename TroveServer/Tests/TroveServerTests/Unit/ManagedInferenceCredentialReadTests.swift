// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import Synchronization
import Testing
@testable import TroveServer


struct ManagedInferenceCredentialReadTests {
    enum AuthorizationOutcome: CaseIterable {
        case allowed, denied, failedAfterSubmission, cancelledAfterSubmission
    }

    private enum Event: Sendable {
        case prepared, authorized, submitted, released, response, cancelled
    }

    private enum AuthorizationFailure: Error {
        case refused
    }

    private final class Trace: Sendable {
        let events = Mutex<[Event]>([])

        func record(_ event: Event) {
            events.withLock { $0.append(event) }
        }

        func snapshot() -> [Event] {
            events.withLock { $0 }
        }
    }

    private struct Fixture {
        let store: ManagedInferenceCredentialStore
        let reference: ManagedInferenceCredentialStore.Reference
        let context: ManagedInferenceCredentialStore.Context
    }

    private static func fixture(_ trace: Trace) throws -> Fixture {
        let resource = try ManagedInferenceCredentialStore.Resource(projectNumber: 1, secretID: "fixture")
        let reference = ManagedInferenceCredentialStore.Reference(resource: resource.name, version: 7)
        let context = ManagedInferenceCredentialStore.Context(groupID: UUID(), connectionID: UUID(), credentialRevision: UUID())
        let key = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let plaintext = Data("fixture-value".utf8)
        let envelope = try key.seal(plaintext, authenticatedData: context.authenticatedData(keyID:))
        let bytes = try JSONSerialization.data(withJSONObject: [
            "name": "\(resource.name)/versions/7",
            "payload": ["data": JSONEncoder().encode(envelope).base64EncodedString()]
        ])
        let store = ManagedInferenceCredentialStore(resource: resource, encryption: key) { method, url, body in
            #expect(method == .get && body == nil && url.path().hasSuffix("/versions/7:access"))
            trace.record(.prepared)
            return .read {
                trace.record(.submitted)
                return .init(response: {
                    trace.record(.response)
                    return bytes
                }, cancel: { trace.record(.cancelled) })
            }
        }
        return Fixture(store: store, reference: reference, context: context)
    }

    @Test(arguments: AuthorizationOutcome.allCases)
    func submitsInsideAuthorizationAndConsumesOnlyAfterRelease(outcome: AuthorizationOutcome) async throws {
        let trace = Trace()
        let fixture = try Self.fixture(trace)
        let read = Task {
            try await fixture.store.access(fixture.reference, context: fixture.context) { handoff in
                if outcome == .denied {
                    throw AuthorizationFailure.refused
                }
                trace.record(.authorized)
                try await handoff()
                #expect(trace.snapshot() == [.prepared, .authorized, .submitted])
                if outcome == .failedAfterSubmission {
                    throw AuthorizationFailure.refused
                }
                if outcome == .cancelledAfterSubmission {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                trace.record(.released)
            }
        }

        switch outcome {
        case .allowed:
            #expect(try await read.value == Data("fixture-value".utf8))
            #expect(trace.snapshot() == [.prepared, .authorized, .submitted, .released, .response])
        case .denied:
            await #expect(throws: ManagedInferenceCredentialStore.Failure.unavailable) { try await read.value }
            #expect(trace.snapshot() == [.prepared])
        case .failedAfterSubmission:
            await #expect(throws: ManagedInferenceCredentialStore.Failure.unavailable) { try await read.value }
            #expect(trace.snapshot() == [.prepared, .authorized, .submitted, .cancelled])
        case .cancelledAfterSubmission:
            await #expect(throws: CancellationError.self) { try await read.value }
            #expect(trace.snapshot() == [.prepared, .authorized, .submitted, .cancelled, .released])
        }
    }
}
