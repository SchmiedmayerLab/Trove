// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes


struct CollectionOmissionIdentityTests {
    @Test
    func nativeOmissionIDMatchesTheWireVector() throws {
        let source = try #require(UUID(uuidString: "020b5cb6-1757-4fd8-bbb2-35fdaac13277"))
        let date = TroveDateTranscoder()
        let record = try Components.Schemas.CollectionOmissionRecord(
            kind: .recordRefused,
            profile: "https://example.org/StructureDefinition/synthetic",
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            sourceRecord: .init(
                system: "https://example.org/NamingSystem/healthkit-native-record",
                value: "8a8e0f5e-41f3-4b7e-9d5d-9d0f6c7f8a01"
            ),
            effectiveStart: date.decode("2027-01-15T08:00:00.123456Z"),
            effectiveEnd: date.decode("2027-01-15T08:01:00.654321Z"),
            reasons: [.init(code: "mobile-input.value-outside-domain", location: "HKSample.value")]
        )
        #expect(try record.deterministicNativeID(sourceID: source).uuidString.lowercased() == "1dc347a5-6692-8b33-b868-1eb00007ecc0")
    }
}
