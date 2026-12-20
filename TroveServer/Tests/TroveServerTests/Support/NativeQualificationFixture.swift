// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
@testable import TroveServer


enum NativeQualificationFixture {
    static let identity = "sha256:3d9e78eb29a7d92bb460b14e6e74a0fad151d7044f3b6d0368117df95072ba5e"
    static let bytes = Data("""
    {
      "purpose": "event",
      "contractRevision": "9979c5e1d9f2a67a05c8dcc78cf33e133f89171e",
      "referenceValidatorIdentity": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "buildSHA256": "ca5c52a3031cb73a4f317471e7e83169d10a97b13785841e62aa8d51e9c0f196",
      "guideSHA256": "f921f136c3f62d12c9984952023926c4648736703538c36c9c17e1c259229643",
      "terminologySHA256": "8ff51cd593936e7637aa18aaf93c94c828ec96c62404910966e778de4187b85f",
      "scopeSHA256": "2faa2f05b5b02895c1a132e371ed41ad589984a6fdabd1656e586689a19b8210"
    }
    """.utf8)

    static func router(
        _ outcome: @escaping @Sendable (ExchangeGraph) -> ProfileValidationResult.Outcome?
    ) throws -> FHIRLiveEventRouter {
        let manifest = try JSONDecoder().decode(NativeEventManifest.self, from: bytes)
        let input = NativeEventQualificationInput(base64: bytes.base64EncodedString(), approvedIdentity: identity)
        return try FHIRLiveEventRouter(
            testing: .testing,
            input: input,
            linked: manifest,
            admissionQualified: true,
            referenceIdentity: manifest.referenceValidatorIdentity
        ) { graph in
            outcome(graph).map {
                NativeEventWitness(
                    manifest: manifest,
                    validatorIdentity: identity,
                    inputSHA256: FHIRValidationClient.digest(graph.json),
                    complete: true,
                    admissionQualified: true,
                    outcome: $0
                )
            }
        }
    }
}
