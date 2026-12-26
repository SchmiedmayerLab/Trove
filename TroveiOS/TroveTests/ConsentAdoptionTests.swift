//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit
import UserNotifications


/// The sensors that record after a new consent of the same study was accepted.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ConsentAdoptionTests {
    private typealias Plan = Components.Schemas.ParticipantCollectionPlan

    enum Connection { case online, offline, stalled }

    private final class SilentCenter: ParticipantTaskReminders.NotificationCenter {
        func authorizationStatus() async -> UNAuthorizationStatus { .denied }
        func requestAuthorization() async throws -> Bool { false }
        func pendingRequests() async -> [ParticipantTaskReminders.PendingRequest] { [] }
        func deliveredIdentifiers() async -> [String] { [] }
        func removePending(_ identifiers: [String]) {}
        func removeDelivered(_ identifiers: [String]) {}
        func add(_ reminder: ParticipantTaskReminders.Reminder) async throws {}
    }

    /// Serves one plan and its enrollment, or behaves like a missing or a stalled connection. Announces the later task request.
    private struct PlanTransport: ClientTransport {
        let plan: Plan
        let connection: Connection
        let taskRequests = AsyncStream<Void>.makeStream()

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            let isTaskRequest = operationID == Operations.GetParticipantTasks.id
            if isTaskRequest { taskRequests.continuation.yield() }
            if connection == .stalled { try await Task.sleep(for: .seconds(600)) }
            guard connection == .online, !isTaskRequest else { throw URLError(.notConnectedToInternet) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let bytes: Data
            if operationID == Operations.GetParticipantEnrollments.id {
                let enrollment = Trove.Enrollment(
                    id: plan.enrollmentId,
                    studyId: plan.studyId,
                    participantId: "participant",
                    currentRevision: 2,
                    stateVersion: plan.stateVersion,
                    enrolledAt: plan.windows[0].start,
                    studyExecution: .active
                )
                bytes = try encoder.encode([enrollment])
            } else {
                bytes = try encoder.encode(plan)
            }
            return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(bytes))
        }
    }

    private static let start = Date(timeIntervalSince1970: 1_700_000_000)
    private static let adoption = start.addingTimeInterval(3600)

    private static func requirements(_ tokens: [String]) -> [Components.Schemas.CollectionPlanRequirement] {
        tokens.flatMap { token in
            SensorKitCollectionCapabilities.outputs(for: token).map {
                .init(profile: $0.profile, sourceTypeIdentifier: token, sourceKind: .participantApp, start: start)
            }
        }
    }

    private static func plan() -> Plan {
        let window = Components.Schemas.ConsentCollectionWindow(
            consentId: UUID().uuidString.lowercased(),
            publicationId: UUID().uuidString.lowercased(),
            revision: 1,
            start: start,
            requirements: requirements(["SRSensor.onWristState", "SRSensor.pedometerData"])
        )
        return .init(
            enrollmentId: UUID().uuidString.lowercased(),
            studyId: UUID().uuidString.lowercased(),
            title: .init([.enUS: "Sensor study"]),
            stateVersion: 1,
            asOf: start,
            windows: [window],
            studyExecution: .active
        )
    }

    /// The new consent keeps the wrist state and drops the pedometer.
    private static func adopting(_ plan: Plan) -> Plan {
        var next = plan
        next.windows[0].end = adoption
        for index in next.windows[0].requirements.indices { next.windows[0].requirements[index].end = adoption }
        next.windows.append(.init(
            consentId: UUID().uuidString.lowercased(),
            publicationId: UUID().uuidString.lowercased(),
            revision: 2,
            start: adoption,
            requirements: requirements(["SRSensor.onWristState"])
        ))
        next.stateVersion = 2
        next.asOf = adoption
        return next
    }

    private static func command(for plan: Plan) throws -> PendingConsentCommand {
        let enrollment = try #require(UUID(uuidString: plan.enrollmentId))
        return PendingConsentCommand(evidence: .init(
            enrollmentID: enrollment,
            commandID: UUID(),
            studyID: try #require(UUID(uuidString: plan.studyId)),
            studyTitle: "Sensor study",
            reviewedRevision: 2,
            reviewedBundleSHA256: nil,
            clientCapabilities: .init(definitionSchemaVersions: ["schema"], executionCapabilities: ["first"]),
            presentation: .init(presentationId: UUID().uuidString, locale: "en-US", digest: String(repeating: "b", count: 64)),
            enrollmentETag: "\"enrollment-1\"",
            expectedEnrollmentVersion: plan.stateVersion,
            responses: .init(selects: .init(additionalProperties: [:]))
        ), pdf: Data([1]))
    }

    private static func receipt(for command: PendingConsentCommand) -> Components.Schemas.ConsentRecordResponse {
        .init(
            id: UUID().uuidString,
            enrollmentId: command.evidence.enrollmentID.uuidString,
            revision: 2,
            userResponses: command.evidence.responses,
            presentation: command.evidence.presentation,
            acceptedEnrollmentVersion: command.evidence.expectedEnrollmentVersion + 1,
            createdAt: adoption
        )
    }

    /// The next pass stops every sensor that the retained plan does not name, before it reads a new one.
    /// A stalled connection ends like a missing one: the consent stays accepted, and the journal is free while the task
    /// refresh still waits.
    @Test(arguments: [Connection.online, .offline, .stalled])
    func aSensorTheStudyStillRequestsKeepsRecording(connection: Connection) async throws {
        let root = URL.temporaryDirectory.appending(path: "trove-consent-adoption-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = KeycloakSessionLifecycle()
        let issuer = try #require(URL(string: "https://identity.example.test/realm"))
        try lifecycle.install(subject: "participant", issuer: issuer, for: lifecycle.generation)
        let session = try #require(lifecycle.snapshot)
        let before = Self.plan(), after = Self.adopting(before)
        let transport = PlanTransport(plan: after, connection: connection)
        let api = TroveAPIModule(
            sessionLifecycle: lifecycle,
            applicationSupport: root,
            reminders: ParticipantTaskReminders(center: SilentCenter(), now: { Self.adoption }),
            transport: transport
        )
        api.configure()
        let command = try Self.command(for: before)
        try await api.withParticipantJournal(for: session) { journal, scope, _ in
            let snapshot = try ParticipantCollectionSnapshot(plans: [before], enrollmentIDs: [command.evidence.enrollmentID])
            try await journal.retainCollectionSnapshot(snapshot, replacing: journal.collectionState())
            try await journal.stageConsent(command, expectedScope: scope)
        }

        let limit: Duration = connection == .stalled ? .milliseconds(200) : .seconds(15)
        let receipt = Self.receipt(for: command)
        let resolving = Task {
            defer { transport.taskRequests.continuation.finish() }
            try await api.resolveConsent(command, receipt: receipt, for: session, planLimit: limit)
        }
        // The stream also ends when the consent is resolved. A stalled request stays open until the cancellation below.
        let requestsTasks = await transport.taskRequests.stream.contains { _ in true }
        #expect(requestsTasks)

        #expect(try await !api.hasPendingConsent(enrollment: command.evidence.enrollmentID, for: session))
        let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { _, _ in })
        let stopped = try await api.withParticipantJournal(for: session) { journal, _, _ in
            try await SensorDataSession.recordingRestrictions(in: journal, recording: recording, includeUnpermitted: true).sensors
        }
        #expect(stopped == (connection == .online ? [.pedometer] : [.onWrist, .pedometer]))
        resolving.cancel()
        try await resolving.value
    }
}
