//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveSensorKitFHIR
import Testing
@testable import TroveServer


/// Grove discloses `SRSleepSession.identifier` verbatim; the receiver accepts only its UUID text.
struct FHIRSleepSessionIdentifierTests {
    static let sleepSystem = "https://example.test/sensor-sleep-session"
    static let nativeSystem = "https://example.test/sensor-native-record"
    static let uppercase = "5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47"

    static func bytes(
        _ identifier: String?, sleepSystem: String? = sleepSystem, nativeSystem: String? = nil
    ) async throws -> Data {
        var options = SensorKitFHIRExporter.Options()
        if let sleepSystem {
            options.sleepSessionIdentifier = .authorized(system: try IdentifierSystem(sleepSystem))
        }
        if let nativeSystem {
            options.nativeIdentifier = .authorized(system: try IdentifierSystem(nativeSystem))
        }
        let record = SensorKitSleepSessionRecord(
            sourceRecordID: FHIRSensorKitFixture.sourceID,
            session: DateInterval(start: FHIRSensorKitFixture.start, end: FHIRSensorKitFixture.end),
            nativeSessionIdentifier: identifier
        )
        return try await FHIRSensorKitFixture.bytes(.sleepSession(record), options: options)
    }

    @Test("A sleep session's UUID text in either canonical case is retained exactly as a sleep-session identifier", arguments: [
        uppercase, uppercase.lowercased()
    ])
    func acceptsCanonicalUUIDText(_ identifier: String) async throws {
        let bytes = try await Self.bytes(identifier)
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
        #expect(event.sleepSessionIdentifiers == [.init(system: Self.sleepSystem, value: identifier)])
        #expect(event.nativeRecordIdentifiers.isEmpty)
        #expect(event.rawBytes == bytes)
    }

    @Test("Without a session identifier, the disclosed record UUID remains the one candidate")
    func recordUUIDIsTheCandidateWithoutASessionIdentifier() async throws {
        let bytes = try await Self.bytes(nil, nativeSystem: Self.nativeSystem)
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
        #expect(event.sleepSessionIdentifiers == [
            .init(system: Self.nativeSystem, value: FHIRSensorKitFixture.sourceID.value)
        ])
        #expect(event.nativeRecordIdentifiers.isEmpty)
    }

    @Test("Text other than canonical UUID text fails closed", arguments: [
        "5f0c2b9a-1D4E-4C7B-8A3F-6E2D9B1C0A47",
        "{5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47}",
        "5F0C2B9A1D4E4C7B8A3F6E2D9B1C0A47",
        " 5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47",
        "5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47\n",
        "native-session"
    ])
    func refusesOtherText(_ identifier: String) async throws {
        let bytes = try await Self.bytes(identifier)
        #expect {
            try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
        } throws: { ($0 as? ServerError)?.status.code == 422 }
    }

    @Test("A sleep session carries at most one governed identifier and no sync identifier", arguments: ["second", "sync"])
    func refusesAdditionalIdentifiers(_ kind: String) async throws {
        let bytes = try await Self.bytes(Self.uppercase)
        var bundle = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        // Reserializing alone keeps the graph admissible, so a refusal below comes from the added identifier.
        _ = try FHIRPointProjection.project(validatedBytes: JSONSerialization.data(withJSONObject: bundle), validatorIdentity: "test-only")
        var entries = try #require(bundle["entry"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { ($0["resource"] as? [String: Any])?["resourceType"] as? String == "Observation" })
        var observation = try #require(entries[index]["resource"] as? [String: Any])
        var identifiers = try #require(observation["identifier"] as? [[String: Any]])
        identifiers.append(kind == "second" ? ["system": Self.nativeSystem, "value": FHIRSensorKitFixture.sourceID.value] : [
            "type": ["coding": [["system": FHIRSyncRecordIdentifier.typeSystem, "code": FHIRSyncRecordIdentifier.typeCode]]],
            "system": Self.sleepSystem + "/healthkit-sync-identifier/org.example.writer",
            "value": "sync"
        ])
        observation["identifier"] = identifiers
        entries[index]["resource"] = observation
        bundle["entry"] = entries
        let changed = try JSONSerialization.data(withJSONObject: bundle)
        #expect {
            try FHIRPointProjection.project(validatedBytes: changed, validatorIdentity: "test-only")
        } throws: { ($0 as? ServerError)?.status.code == 422 }
    }

    @Test("Uppercase UUID text stays refused on other SensorKit outputs")
    func otherOutputsKeepLowercaseNativeUUIDs() async throws {
        var options = SensorKitFHIRExporter.Options()
        options.nativeIdentifier = .authorized(system: try IdentifierSystem(Self.nativeSystem))
        let record = try FHIRSensorKitFixture.record(.onWrist)
        let accepted = try FHIRPointProjection.project(
            validatedBytes: await FHIRSensorKitFixture.bytes(record, options: options), validatorIdentity: "test-only"
        )
        let lowercase = FHIRSensorKitFixture.sourceID.value
        #expect(accepted.nativeRecordIdentifiers == [.init(system: Self.nativeSystem, value: lowercase)])
        #expect(accepted.sleepSessionIdentifiers.isEmpty)
        let uppercased = Data(String(decoding: try await FHIRSensorKitFixture.bytes(record, options: options), as: UTF8.self)
            .replacingOccurrences(of: "\"value\":\"\(lowercase)\"", with: "\"value\":\"\(lowercase.uppercased())\"").utf8)
        try #require(uppercased != (try await FHIRSensorKitFixture.bytes(record, options: options)))
        #expect {
            try FHIRPointProjection.project(validatedBytes: uppercased, validatorIdentity: "test-only")
        } throws: { ($0 as? ServerError)?.status.code == 422 }
    }
}
