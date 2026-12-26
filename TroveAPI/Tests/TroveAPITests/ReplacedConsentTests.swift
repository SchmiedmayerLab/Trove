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


/// The device removes queued data that a replaced consent no longer covers, and keeps the data it covers.
struct ReplacedConsentTests {
    private typealias Fixture = HeartRatePlannerFixture
    private typealias Plan = Components.Schemas.ParticipantCollectionPlan

    /// The app can stay in the background after the consent, so no refresh follows.
    @Test
    func anAcceptedConsentEndsTheEarlierOneBeforeTheNextRefresh() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let plan = Fixture.plan(), other = Fixture.plan()
            let before = try await Fixture.retain([plan, other], in: journal)
            let consent = try Self.consent(plan), otherConsent = try Self.consent(other)
            let earlier = try await Self.stage("earlier", at: 199, for: [consent], in: journal)
            let refused = try await Self.stage("refused", at: 200, for: [consent], in: journal)
            let shared = try await Self.stage("shared", at: 250, for: [consent, otherConsent], in: journal)
            try await journal.block(refused, reason: .rejected(statusCode: 403))

            try await Self.accept(plan, at: 200, in: journal)
            #expect(try await journal.pendingDeliveryIDs() == [earlier, shared])
            let targets = try await journal.loadAttempt(shared).commitment.targetIntent.targets.map(\.consentID)
            #expect(targets == [otherConsent])
            let state = try await journal.collectionState()
            let snapshot = try #require(state.snapshot)
            #expect(state.revision != before.revision)
            #expect(try snapshot.consentIDs(forHeartRateAt: Fixture.date(200)) == [otherConsent])
            #expect(try Set(snapshot.consentIDs(forHeartRateAt: Fixture.date(199))) == [consent, otherConsent])
        }
    }

    /// The anchor passed the samples between the adoption and the refresh, so a type that stays is read again.
    @Test
    func theNewPlanReadsATypeThatStaysFromTheAdoption() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let plan = Fixture.plan()
            let first = try await Fixture.retain([plan], in: journal)
            _ = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: first, at: Fixture.liveStart)
            try await Self.accept(plan, at: 200, in: journal)
            let between = try await journal.collectionState()
            let reduced = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: between, at: Fixture.date(300))
            for query in reduced.queries {
                _ = try await journal.stage(from: query.checkpoint, nextCursor: Data([9]), payloads: [], queryExhausted: true)
            }
            var next = Fixture.adopt(plan, at: 200, start: 200)
            next.asOf = Fixture.date(400)
            let refreshed = try await Fixture.retain([next], in: journal)
            let after = try await journal.healthKitQueryPlan(for: DeliveryFixture.sourceID, state: refreshed, at: Fixture.date(500))
            #expect(Fixture.ranges(after).contains(Fixture.date(200)..<Fixture.date(500)))
        }
    }

    /// The consent was accepted on another device, so only the refreshed plan shows it.
    @Test
    func aRefreshRemovesWhatTheEarlierConsentNoLongerCovers() async throws {
        try await DeliveryFixture.withJournal(query: Fixture.definition()) { journal, _ in
            let plan = Fixture.plan()
            _ = try await Fixture.retain([plan], in: journal)
            let consent = try Self.consent(plan)
            let earlier = try await Self.stage("earlier", at: 199, for: [consent], in: journal)
            _ = try await Self.stage("later", at: 200, for: [consent], in: journal)
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            let omissions = try [Self.omission("earlier", at: 199, for: consent), Self.omission("later", at: 200, for: consent)]
            _ = try await journal.stage(
                from: checkpoint, nextCursor: Data([1]), payloads: [], recordingDeclarations: [], omissions: omissions
            )

            _ = try await Fixture.retain([Fixture.adopt(plan, at: 200, start: nil)], in: journal)
            #expect(try await journal.pendingDeliveryIDs() == [earlier])
            var remaining: [String] = []
            for id in try await journal.pendingOmissionIDs() {
                remaining.append(try #require(await journal.omission(id)).recordValue)
            }
            #expect(remaining == ["earlier"])
        }
    }
}


extension ReplacedConsentTests {
    private static func consent(_ plan: Plan) throws -> UUID { try #require(UUID(uuidString: plan.windows[0].consentId)) }

    private static func stage(
        _ value: String, at offset: Double, for consents: [UUID], in journal: EventDeliveryJournal
    ) async throws -> UUID {
        let payload = try DeliveryFixture.payload(sequence: 1, changes: [value])
        let outputs = try #require(payload.targets.first).outputFullURLs
        let targeted = EventDeliveryJournal.Payload(
            bytes: payload.bytes, targets: consents.map { .init(consentID: $0, outputFullURLs: outputs) }, selectedAt: Fixture.date(offset)
        )
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        return try #require(await journal.stage(from: checkpoint, nextCursor: Data(value.utf8), payloads: [targeted]).first)
    }

    private static func omission(_ value: String, at offset: Double, for consent: UUID) throws -> CollectionOmission {
        try .init(
            kind: .recordRefused,
            profile: ParticipantCollectionSnapshot.heartRateProfile,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            recordSystem: DeliveryFixture.identifierRoot(DeliveryFixture.sourceID) + "/NamingSystem/healthkit-native-record",
            recordValue: value,
            effectiveStart: Fixture.date(offset),
            effectiveEnd: nil,
            reasons: [.init(code: "mobile-input.value-outside-domain", location: "HKSample.value")],
            consentIDs: [consent]
        )
    }

    /// Stages and resolves a consent for the next revision, as the app does with the server's receipt.
    private static func accept(_ plan: Plan, at offset: Double, in journal: EventDeliveryJournal) async throws {
        let enrollment = try #require(UUID(uuidString: plan.enrollmentId))
        let command = PendingConsentCommand(evidence: .init(
            enrollmentID: enrollment,
            commandID: UUID(),
            studyID: try #require(UUID(uuidString: plan.studyId)),
            studyTitle: "Synthetic study",
            reviewedRevision: 2,
            reviewedBundleSHA256: nil,
            clientCapabilities: .init(definitionSchemaVersions: ["schema"], executionCapabilities: ["first"]),
            presentation: .init(presentationId: UUID().uuidString, locale: "en-US", digest: String(repeating: "b", count: 64)),
            enrollmentETag: "\"enrollment-\(enrollment.uuidString)-v1\"",
            expectedEnrollmentVersion: plan.stateVersion,
            responses: .init(selects: .init(additionalProperties: [:]))
        ), pdf: Data([1]))
        try await journal.stageConsent(command, expectedScope: DeliveryFixture.scope)
        try await journal.clearPendingConsent(
            enrollment: enrollment,
            commandID: command.evidence.commandID,
            expectedScope: DeliveryFixture.scope,
            accepted: .init(
                id: UUID().uuidString,
                enrollmentId: plan.enrollmentId,
                revision: 2,
                userResponses: command.evidence.responses,
                acceptedEnrollmentVersion: plan.stateVersion + 1,
                createdAt: Fixture.date(offset)
            )
        )
    }
}
