//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient


struct WithdrawnRecordTests {
    private typealias Plan = Components.Schemas.ParticipantCollectionPlan

    private static let start = Date(timeIntervalSinceReferenceDate: 100)

    private static func stage(_ value: String, for consents: [UUID], in journal: EventDeliveryJournal) async throws -> UUID {
        let payload = try DeliveryFixture.payload(sequence: 1, changes: [value])
        let outputs = try #require(payload.targets.first).outputFullURLs
        let targeted = EventDeliveryJournal.Payload(
            bytes: payload.bytes, targets: consents.map { .init(consentID: $0, outputFullURLs: outputs) }
        )
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        return try #require(await journal.stage(from: checkpoint, nextCursor: Data(value.utf8), payloads: [targeted]).first)
    }

    private static func stageRecording(for consents: [UUID], in journal: EventDeliveryJournal) async throws -> UUID {
        var (payload, declaration) = try RecordingDeliveryFixture.make()
        let output = declaration.outputFullUrl
        payload = .init(
            bytes: payload.bytes,
            targets: consents.map { .init(consentID: $0, outputFullURLs: [output]) },
            recordings: payload.recordings
        )
        declaration.targets = consents.map { .init(consentId: $0.uuidString.lowercased(), outputFullUrls: [output]) }
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        let ids = try await journal.stage(from: checkpoint, nextCursor: Data([1]), payloads: [payload], recordingDeclarations: [[declaration]])
        return try #require(ids.first)
    }

    private static func consent(_ plan: Plan) throws -> UUID {
        try #require(plan.windows.first.flatMap { UUID(uuidString: $0.consentId) })
    }

    private static func plan() -> Plan {
        .init(
            enrollmentId: UUID().uuidString.lowercased(),
            studyId: UUID().uuidString,
            title: .init([.enUS: "Saved Study"]),
            stateVersion: 2,
            asOf: start.addingTimeInterval(10),
            windows: [
                .init(
                    consentId: UUID().uuidString.lowercased(),
                    publicationId: UUID().uuidString.lowercased(),
                    revision: 1,
                    start: start,
                    requirements: [HeartRatePlannerFixture.requirement(start: start)]
                )
            ],
            studyExecution: .active
        )
    }

    private static func refresh(_ journal: EventDeliveryJournal, plans: [Plan], withdrawn: Plan? = nil) async throws {
        let enrollments = plans.map { plan in
            let isWithdrawn = plan.enrollmentId == withdrawn?.enrollmentId
            return Components.Schemas.EnrollmentResponse(
                id: plan.enrollmentId,
                studyId: plan.studyId,
                participantId: DeliveryFixture.scope.subject,
                currentRevision: 1,
                stateVersion: plan.stateVersion + (isWithdrawn ? 1 : 0),
                enrolledAt: start,
                withdrawnAt: isWithdrawn ? start : nil,
                studyExecution: .active
            )
        }
        let client = Client(
            serverURL: try #require(URL(string: DeliveryFixture.scope.backend)),
            configuration: .trove,
            transport: CollectionRefreshTransport(enrollments: enrollments, plans: plans)
        )
        _ = try await ParticipantCollectionRefresh.refresh(
            journal: journal, scope: DeliveryFixture.scope, client: client, fence: .init()
        ) {}
    }

    @Test
    func confirmedWithdrawalRemovesItsRecordsAndSendsASharedRecordForTheOtherStudy() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let leftConsent = try Self.consent(left), activeConsent = try Self.consent(active)
            let exclusive = try await Self.stage("exclusive", for: [leftConsent], in: journal)
            let shared = try await Self.stage("shared", for: [leftConsent, activeConsent], in: journal)
            let other = try await Self.stage("other", for: [activeConsent], in: journal)
            let original = try await journal.loadAttempt(shared)

            try await Self.refresh(journal, plans: [left, active], withdrawn: left)
            #expect(try await journal.pendingDeliveryIDs() == [shared, other])
            #expect(try await !journal.pendingDeliveryIDs().contains(exclusive))
            let retargeted = try await journal.loadAttempt(shared)
            #expect(retargeted.bytes == original.bytes)
            #expect(retargeted.commitment.targetIntent.targets.map(\.consentID) == [activeConsent])
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let transport = DeliveryTransport()
            let statuses = try await EventDeliveryDrainerTests.drainer(reopened, transport: transport).drain().map(\.status)
            #expect(statuses == [.delivered, .delivered])
            let targets = await transport.submittedBatches.flatMap(\.events).flatMap(\.targets)
            #expect(targets.map(\.consentId) == Array(repeating: activeConsent.uuidString.lowercased(), count: 2))
            #expect(try await reopened.pendingDeliveryIDs().isEmpty)
            // The confirmed withdrawal outlives the plan that named its consents.
            _ = try await Self.stage("late", for: [leftConsent], in: reopened)
            try await reopened.removeWithdrawnRecords()
            #expect(try await reopened.pendingDeliveryIDs().isEmpty)
            await reopened.close()
        }
    }

    @Test(arguments: [403, 409])
    func unconfirmedWithdrawalAndRefusalRemoveNothing(statusCode: Int) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let consents = try [Self.consent(left), Self.consent(active)]
            let exclusive = try await Self.stage("exclusive", for: [consents[0]], in: journal)
            let shared = try await Self.stage("shared", for: consents, in: journal)
            let intent = try await journal.loadAttempt(shared).commitment.targetIntent.sha256
            try await journal.stopCollection(for: #require(UUID(uuidString: left.enrollmentId)))
            try await journal.block(exclusive, reason: .rejected(statusCode: statusCode))
            try await journal.block(shared, reason: .rejected(statusCode: statusCode))

            // The plan has no window anymore, while the enrollment list does not show a withdrawal.
            var empty = left
            empty.stateVersion += 1
            empty.windows = []
            try await Self.refresh(journal, plans: [empty, active])
            try await journal.removeWithdrawnRecords()
            #expect(try await journal.pendingDeliveryIDs() == [exclusive, shared])
            #expect(try await journal.status(for: exclusive) == .blocked(.rejected(statusCode: statusCode)))
            #expect(try await journal.status(for: shared) == .blocked(.rejected(statusCode: statusCode)))
            #expect(try await journal.loadAttempt(shared).commitment.targetIntent.sha256 == intent)

            // The next refresh states the withdrawal and still knows the consents of the enrollment.
            try await Self.refresh(journal, plans: [empty, active], withdrawn: empty)
            #expect(try await journal.pendingDeliveryIDs() == [shared])
            let isRefusedForWithdrawal = statusCode == 403
            #expect(try await journal.status(for: shared) == (isRefusedForWithdrawal ? .pending : .blocked(.rejected(statusCode: 409))))
            #expect(try await journal.loadAttempt(shared).commitment.targetIntent.sha256 != intent)
        }
    }

    @Test
    func unansweredSharedRecordKeepsItsTargetsUntilTheServerAnswers() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let shared = try await Self.stage("shared", for: [Self.consent(left), Self.consent(active)], in: journal)
            let attempt = try #require(await journal.prepareAttempt(shared))
            try await Self.refresh(journal, plans: [left, active], withdrawn: left)
            #expect(try await journal.loadAttempt(shared).commitment.targetIntent.sha256 == attempt.commitment.targetIntent.sha256)

            try await journal.block(shared, reason: .rejected(statusCode: 403))
            try await journal.removeWithdrawnRecords()
            #expect(try await journal.status(for: shared) == .pending)
            // The server can still hold the record, so the next attempt asks for a receipt first.
            #expect(try await journal.prepareAttempt(shared)?.custodyWasUncertain == true)
            #expect(try await journal.loadAttempt(shared).commitment.targetIntent.targets.map(\.consentID) == [Self.consent(active)])
        }
    }

    @Test(arguments: [EventDeliveryJournal.BlockReason.rejected(statusCode: 409), .rejected(statusCode: 400), .invalidReceipt], [false, true])
    func blockedRecordLosesTheWithdrawnConsentAndStaysBlocked(reason: EventDeliveryJournal.BlockReason, revoked: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let shared = try await Self.stage("shared", for: [Self.consent(left), Self.consent(active)], in: journal)
            if revoked { try await journal.recordInactiveInstallation(DeliveryFixture.sourceID) }
            try await journal.block(shared, reason: reason)
            try await Self.refresh(journal, plans: [left, active], withdrawn: left)
            #expect(try await journal.status(for: shared) == .blocked(reason))
            #expect(try await journal.loadAttempt(shared).commitment.targetIntent.targets.map(\.consentID) == [Self.consent(active)])
        }
    }

    @Test(arguments: [true, false])
    func recordingFollowsItsRecord(isShared: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let consents = try [Self.consent(left)] + (isShared ? [Self.consent(active)] : [])
            let id = try await Self.stageRecording(for: consents, in: journal)
            let file = try #require(await journal.recordingReferences(for: id).first)
            let original = try #require(await journal.recordingTransfer(for: file.id))
            let fileURL = try await journal.recordingURL(for: file.id)
            try await journal.recordRecordingRegistration(RecordingDeliveryFixture.registration(original), for: file.id)
            try await journal.recordRecordingReceipt(RecordingDeliveryFixture.receipt(original), for: file.id)

            try await Self.refresh(journal, plans: [left, active], withdrawn: left)
            guard isShared else {
                #expect(try await journal.pendingDeliveryIDs().isEmpty)
                #expect(!FileManager.default.fileExists(atPath: fileURL.path))
                return
            }
            #expect(try await journal.reclaimRecordingFiles() == 0)
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let changed = try #require(await reopened.recordingTransfer(for: file.id))
            #expect(changed.recordingID == file.id)
            #expect(changed.transferID != original.transferID)
            #expect(changed.registration == nil && changed.receipt == nil)
            #expect(changed.commitment.declaration.content == original.commitment.declaration.content)
            #expect(changed.commitment.declaration.targets.map(\.consentId) == [try Self.consent(active).uuidString.lowercased()])
            #expect(try await reopened.recordingURL(for: file.id) == fileURL)
            try await reopened.recordRecordingReceipt(RecordingDeliveryFixture.receipt(changed), for: file.id)
            await reopened.close()
        }
    }

    @Test
    func omissionsFollowTheSameRule() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let left = Self.plan(), active = Self.plan()
            try await Self.refresh(journal, plans: [left, active])
            let leftConsent = try Self.consent(left), activeConsent = try Self.consent(active)
            let omissions = try [
                CollectionOmissionDeliveryTests.omission(value: "exclusive", consents: [leftConsent]),
                CollectionOmissionDeliveryTests.omission(value: "shared", consents: [leftConsent, activeConsent]),
                CollectionOmissionDeliveryTests.omission(value: "queued-twice", consents: [leftConsent, activeConsent]),
                CollectionOmissionDeliveryTests.omission(value: "queued-twice", consents: [activeConsent])
            ]
            try await CollectionOmissionDeliveryTests.stage(omissions, in: journal, cursor: Data([1]))
            for id in try await journal.pendingOmissionIDs() {
                try await journal.blockOmission(id, reason: .rejected(statusCode: 403))
            }
            try await Self.refresh(journal, plans: [left, active], withdrawn: left)

            var remaining: [CollectionOmission] = []
            for id in try await journal.pendingOmissionIDs() {
                remaining.append(try #require(await journal.omission(id)))
            }
            #expect(remaining.count == 2)
            #expect(remaining.allSatisfy { $0.consentIDs == [activeConsent] })
            #expect(Set(remaining.map(\.recordValue)) == ["shared", "queued-twice"])
        }
    }
}
