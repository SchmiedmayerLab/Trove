//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveHealthKit
import GroveSensorKit
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit


/// Refuses every request of a collection pass and records which ones were sent.
private actor RefusingTransport: ClientTransport {
    private(set) var operations: [String] = []

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        operations.append(operationID)
        guard operationID == Operations.GetParticipantEnrollments.id else {
            return (.init(status: .init(code: 422)), nil)
        }
        // An enrollment without a valid identifier fails the refresh for good, unlike a missing connection.
        let enrollment = Trove.Enrollment(
            id: "invalid",
            studyId: UUID().uuidString,
            participantId: "participant",
            currentRevision: 1,
            stateVersion: 1,
            enrolledAt: Date(timeIntervalSince1970: 1_000),
            studyExecution: .active
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode([enrollment])))
    }
}


extension CollectionRefreshRuntimeTests {
    private enum SensorFailure: Error { case read }

    /// The plan refresh, HealthKit and the first sensor fail, and every step after each of them still runs.
    @Test
    func aSyncRunsEveryStepAfterEachFailure() async throws {
        let fixture = try Fixture()
        try fixture.finishSignIn(as: Fixture.snapshot(), retained: false)
        let owner = try #require(fixture.session)
        let transport = RefusingTransport()
        let api = TroveAPIModule(sessionLifecycle: fixture.lifecycle, transport: transport)
        api.configure()
        var sensors: [SensorKitCollectionSource] = []
        var session = HealthDataSession(api: api, healthKit: GroveHealthKit.HealthKit(), sensorKit: GroveSensorKit.SensorKit(), session: owner)
        session.readSensors = { steps in
            _ = try await SensorDataSession.readEach([.onWrist, .pedometer], steps: steps) { source in
                sensors.append(source)
                if source == .onWrist { throw SensorFailure.read }
                return true
            }
            return .ready
        }
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await bindInstall(.healthkit, in: journal)
            try await stageOmission(in: journal)
            // The pass reports its first failure.
            await #expect(throws: ParticipantCollectionSnapshot.CollectionError.invalidPlan) {
                try await session.perform(.sync, journal: journal)
            }
            #expect(try await journal.pendingOmissionIDs().count == 1)
        }) { _, _ in }
        #expect(sensors == [.onWrist, .pedometer])
        let operations = await transport.operations
        #expect(operations == [
            Operations.GetParticipantEnrollments.id,
            Operations.GetParticipantSourceInstallation.id,
            Operations.SubmitParticipantOmissions.id
        ])
    }

    /// Leaves one queued entry in the journal that the upload has to report.
    private func stageOmission(in journal: EventDeliveryJournal) async throws {
        let setup = try #require(await journal.sourceSetups().first)
        let sourceID = try #require(setup.binding.flatMap { UUID(uuidString: $0.source.id) })
        let omission = try CollectionOmission(
            kind: .recordRefused,
            profile: "https://study.example.test/StructureDefinition/heart-rate",
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            recordSystem: "https://study.example.test/record",
            recordValue: "synthetic",
            effectiveStart: Date(timeIntervalSince1970: 1_000),
            effectiveEnd: nil,
            reasons: [.init(code: "conversion.refused", location: "sample")],
            consentIDs: [UUID()]
        )
        _ = try await journal.stage(
            from: journal.checkpoint(for: sourceID), nextCursor: Data([1]), payloads: [], recordingDeclarations: [], omissions: [omission]
        )
    }
}
