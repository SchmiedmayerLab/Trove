//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveSensorKitFHIR
import Testing
import TroveAPIClient
@testable import TroveSensorKit


struct SensorKitSleepSessionDisclosureTests {
    private static let uppercase = "5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47"

    private static func identifier(of record: SensorKitRecord) -> String? {
        guard case .sleepSession(let session) = record else {
            return nil
        }
        return session.nativeSessionIdentifier
    }

    private static func session(_ identifier: String?, end: Date = Date(timeIntervalSince1970: 1_787_003_600)) -> SensorKitRecord {
        .sleepSession(SensorKitSleepSessionRecord(
            sourceRecordID: SensorKitSourceRecordID(UUID()),
            session: DateInterval(start: end.addingTimeInterval(-600), end: end),
            nativeSessionIdentifier: identifier
        ))
    }

    private static func observationIdentifiers(_ bytes: Data, system: String) throws -> [String] {
        let bundle = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let resources = try #require(bundle["entry"] as? [[String: Any]]).compactMap { $0["resource"] as? [String: Any] }
        let observation = try #require(resources.first { $0["resourceType"] as? String == "Observation" })
        let identifiers = observation["identifier"] as? [[String: Any]] ?? []
        return identifiers.filter { $0["system"] as? String == system }.compactMap { $0["value"] as? String }
    }

    /// The adapter's exporter and payload preparation: the identifier the receiver accepts reaches the Observation under
    /// the store's sleep-session system; any other text is withheld and the session is still prepared.
    @Test(arguments: [(uppercase, true), ("native-session", false)])
    func preparedSessionCarriesOnlyAnAcceptedIdentifier(_ identifier: String, disclosed: Bool) async throws {
        let fixture = SensorKitRecordingFixture(contract: .sleepSession)
        let snapshot = try fixture.snapshot(includeRecording: false)
        try await fixture.journal.withJournal(sourceToken: fixture.entry.sourceToken, collectionSnapshot: snapshot) { journal, _ in
            let source = try #require(await journal.sourceSetup(for: fixture.journal.localID).binding?.source)
            let facts = try fixture.journal.batch().facts
            let record = Self.session(identifier, end: fixture.journal.instant.addingTimeInterval(-60))
            guard case .sleepSession(let session) = record else {
                throw CocoaError(.featureUnsupported)
            }
            let input = try SensorKitAcquisition.Input(
                sourceID: session.sourceRecordID,
                sourceToken: fixture.entry.sourceToken,
                profile: #require(SensorKitAcquisition.requiredProfiles(for: fixture.entry).first),
                record: record,
                digest: Data(repeating: 2, count: 32),
                start: session.session.start,
                end: session.session.end
            )
            let exporter = try await SensorKitAcquisition.exporter(
                source: source, privacy: journal.identityScope(for: fixture.journal.sourceID), facts: facts
            )
            let prepared = try await SensorKitAcquisition.payloads(
                [input], exporter: exporter, facts: facts, snapshot: snapshot, limits: journal.configuredLimits
            )
            let bytes = try #require(prepared.payloads.first?.bytes)
            #expect(prepared.payloads.count == 1)
            let system = try source.sleepSessionIdentifierSystem().rawValue
            #expect(try Self.observationIdentifiers(bytes, system: system) == (disclosed ? [identifier] : []))
        }
    }

    @Test(arguments: [uppercase, uppercase.lowercased()])
    func canonicalUUIDTextIsDisclosed(_ identifier: String) {
        let record = Self.session(identifier)
        #expect(Self.identifier(of: SensorKitAcquisition.disclosable(record)) == identifier)
    }

    @Test(arguments: ["5f0c2b9a-1D4E-4C7B-8A3F-6E2D9B1C0A47", "{5F0C2B9A-1D4E-4C7B-8A3F-6E2D9B1C0A47}", "native-session"])
    func otherTextIsWithheldWhileTheSessionRemains(_ identifier: String) {
        let record = Self.session(identifier)
        let disclosed = SensorKitAcquisition.disclosable(record)
        guard case .sleepSession(let original) = record, case .sleepSession(let session) = disclosed else {
            Issue.record("The sleep session was not kept")
            return
        }
        #expect(session.nativeSessionIdentifier == nil)
        #expect(session.sourceRecordID == original.sourceRecordID && session.session == original.session)
    }
}
