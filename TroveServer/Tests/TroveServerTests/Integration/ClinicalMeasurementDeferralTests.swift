//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
@testable import TroveServer
import Vapor


/// A device clock that runs ahead of the server dates the end of a measurement after its receipt.
struct ClinicalMeasurementDeferralTests {
    private static let deferral = "Measurement Time Not Reached"

    /// A whole second far enough ahead that every tested receive time follows the fixture's consents.
    private static func measurementEnd() -> Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 400)
    }

    private static func authorizedStudies(
        _ outputs: [ClinicalGrantStore.Output],
        at receivedAt: Date,
        fixture: ClinicalEventStoreTests.Fixture,
        on app: Application,
        requireCustodyCoverage: Bool = true
    ) async throws -> Int {
        try await app.db.transaction { transaction in
            try await ClinicalGrantStore(
                database: transaction, source: fixture.source, context: ClinicalEventStoreTests.participant, acceptedAt: receivedAt
            )
            .authorities(
                outputs: outputs, intent: ClinicalEventIntent(targets: [fixture.targets[0]]), requireCustodyCoverage: requireCustodyCoverage
            )
            .count
        }
    }

    @discardableResult
    private static func retain(
        _ entry: CollectionOmissionEntry, at receivedAt: Date, fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws -> CollectionOmissionStore.Outcome {
        try await CollectionOmissionStore.admissionTransaction(on: app.db) { transaction in
            let context = ClinicalEventStoreTests.participant
            let source = try await ClinicalEventStore(database: transaction)
                .lockSourceOwner(sourceID: fixture.source.id, context: context, on: transaction)
            return try await CollectionOmissionStore(
                database: transaction, source: source, auditContext: context.auditContext, providerConnection: nil
            )
            .retain(entry, receivedAt: receivedAt)
        }
    }

    private static func withdraw(_ fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
        }
    }

    private static func expect(status: Int, wait: Int?, _ operation: () async throws -> Void) async {
        await #expect { try await operation() } throws: { error in
            guard let error = error as? ServerError else {
                return false
            }
            return error.status.code == status && error.clockWait == wait && (wait == nil || error.title == deferral)
        }
    }

    @Test(arguments: [(0.001, 503, 1), (TaskResultEvidence.clockTolerance, 503, 300), (TaskResultEvidence.clockTolerance + 1, 403, nil)])
    func aMeasurementAheadOfTheClockWaitsOnlyWithinTheTolerance(ahead: Double, status: Int, wait: Int?) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let end = Self.measurementEnd()
            let receivedAt = end.addingTimeInterval(-ahead)
            let outputs = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: end).collectionOutputs
            await Self.expect(status: status, wait: wait) {
                _ = try await Self.authorizedStudies(outputs, at: receivedAt, fixture: fixture, on: app)
            }
            #expect(try await Self.authorizedStudies(outputs, at: end, fixture: fixture, on: app) == 1)

            let entry = try CollectionOmissionEntry(
                CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: end)
            )
            await Self.expect(status: status, wait: wait) {
                try await Self.retain(entry, at: receivedAt, fixture: fixture, on: app)
            }
            #expect(try await CollectionOmissionTests.count("collection_omissions", on: app) == 0)
            try await Self.retain(entry, at: end, fixture: fixture, on: app)
            #expect(try await CollectionOmissionTests.count("collection_omissions", on: app) == 1)
        }
    }

    @Test
    func aWithdrawalBeforeTheRetryRefusesTheRecordAndTheOmission() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let end = Self.measurementEnd()
            let first = end.addingTimeInterval(-60)
            let outputs = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: end).collectionOutputs
            let entry = try CollectionOmissionEntry(
                CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: end)
            )
            await Self.expect(status: 503, wait: 60) {
                _ = try await Self.authorizedStudies(outputs, at: first, fixture: fixture, on: app)
            }
            await Self.expect(status: 503, wait: 60) { try await Self.retain(entry, at: first, fixture: fixture, on: app) }

            try await Self.withdraw(fixture, on: app)

            await Self.expect(status: 403, wait: nil) {
                _ = try await Self.authorizedStudies(outputs, at: end, fixture: fixture, on: app)
            }
            await Self.expect(status: 403, wait: nil) { try await Self.retain(entry, at: end, fixture: fixture, on: app) }
            #expect(try await CollectionOmissionTests.count("collection_omissions", on: app) == 0)
        }
    }

    @Test
    func admissionRetainsNothingWhileItWaits() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            for (ahead, status) in [(200.0, 503), (600, 403)] {
                let event = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: Date().addingTimeInterval(ahead))
                await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    await #expect {
                        try await ClinicalEventStore(database: app.db).accept(
                            event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation
                        )
                    } throws: { ($0 as? ServerError)?.status.code == status }
                }
                try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            }
        }
    }

    /// Closing data collection is final, so the device learns of it at once and removes what it holds.
    @Test
    func aClosedStudyRefusesBeforeTheMeasurementIsReached() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            let end = Date().addingTimeInterval(200)
            let event = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: end)
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await Self.expect(status: 410, wait: nil) {
                    _ = try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation
                    )
                }
            }
            let entry = try CollectionOmissionEntry(
                CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: end)
            )
            guard case .allTargetsClosed = try await Self.retain(entry, at: Date(), fixture: fixture, on: app) else {
                Issue.record("An omission for a closed study waited for the clock")
                return
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func aSubmittedOmissionAheadOfTheClockIsReportedForARetry() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let omissions = [200.0, 600, 0].map { ahead in
                CollectionOmissionTests.omission(
                    source: fixture.source, consents: [fixture.consentIDs[0]], start: Date().addingTimeInterval(ahead)
                )
            }
            let results = try await CollectionOmissionTests.submit(omissions, fixture: fixture, on: app)
            try #require(results.count == 3)
            #expect(results[0].status == 503 && results[1].status == 403)
            #expect((1...200).contains(results[0].retryAfter ?? 0) && results[1].retryAfter == nil)
            #expect(results[2].receipt != nil)
            #expect(try await CollectionOmissionTests.count("collection_omissions", on: app) == 1)
        }
    }

    /// A provider worker grants single outputs of a retained record, so only those outputs have to be reached.
    @Test
    func attributionWaitsOnlyForTheSelectedOutputs() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let end = Self.measurementEnd()
            var outputs = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: end).collectionOutputs
            let selected = try #require(outputs.first)
            outputs.append(try .init(
                fullURL: "urn:uuid:later",
                profile: selected.profile,
                measurementBounds: .init(start: end.addingTimeInterval(60)),
                codeSystem: selected.codeSystem,
                code: selected.code,
                sourceTypeIdentifier: selected.sourceTypeIdentifier
            ))
            let attributed = try await Self.authorizedStudies(outputs, at: end, fixture: fixture, on: app, requireCustodyCoverage: false)
            #expect(attributed == 1)
            await Self.expect(status: 503, wait: 60) {
                _ = try await Self.authorizedStudies(outputs, at: end, fixture: fixture, on: app)
            }
        }
    }
}
