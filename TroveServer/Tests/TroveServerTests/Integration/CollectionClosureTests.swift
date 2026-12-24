// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import PostgresNIO
import SQLKit
import Testing
import TroveAPIServer
import Vapor
import VaporTesting


@testable import TroveServer


/// Records captured inside an accepted window are admitted until the study closes data collection.
struct CollectionClosureTests {
    private typealias Store = ClinicalEventStoreTests

    /// A record measured before the enrollment ended is admitted afterwards under its original consent and revision.
    @Test
    func lateRecordIsAdmittedWhileDataCollectionIsOpen() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE enrollments SET ends_at = \(bind: Date()) WHERE id = \(bind: fixture.enrollmentIDs[0])").run()
            try await AuthContext.$current.withValue(Store.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                )
            }
            let grant = try #require(try await sql.raw("SELECT consent_id, revision, accepted_at FROM study_data_grants").first())
            #expect(try grant.decode(column: "consent_id", as: UUID.self) == fixture.consentIDs[0])
            #expect(try grant.decode(column: "revision", as: Int.self) == 1)
            let ended = try #require(try await Enrollment.find(fixture.enrollmentIDs[0], on: app.db)?.endsAt)
            #expect(try grant.decode(column: "accepted_at", as: Date.self) > ended)
        }
    }

    /// The closed study's target is refused and recorded; the open study still receives the shared record.
    @Test
    func sharedRecordIsAdmittedOnlyForTheOpenStudy() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            let store = ClinicalEventStore(database: app.db)
            let receipt = try await AuthContext.$current.withValue(Store.participant) {
                try await store.accept(event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation)
            }
            #expect(receipt.nodeCount == 2)
            try await Store.expectRows(events: 1, nodes: 2, facts: 1, grants: 1, on: app.db)
            #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 0)
            #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 1)
            try await Self.expectRefusals([(fixture.studyIDs[0], fixture.consentIDs[0])], on: app)
        }
    }

    /// A record for closed studies only is refused with 410; the refusal is recorded without admitting custody.
    @Test
    func recordForAClosedStudyIsRefusedAndRecorded() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            await AuthContext.$current.withValue(Store.participant) {
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status == .gone }
            }
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            try await Self.expectRefusals([(fixture.studyIDs[0], fixture.consentIDs[0])], on: app)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL row locks"))
    func blockedRefusalAuditKeepsAuthorityLocked() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            let pending = try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("LOCK TABLE audit_events IN SHARE MODE").run()
                let admission = Task {
                    try await AuthContext.$current.withValue(Store.participant) {
                        try await ClinicalEventStore(database: app.db).accept(
                            event,
                            sourceID: fixture.source.id,
                            targets: fixture.targets(for: event, studies: [0]),
                            installation: fixture.installation
                        )
                    }
                }
                do {
                    try await Self.waitForRefusalAudit(on: sql)
                    try await Self.expectLocked("participants", id: fixture.source.participantID, on: sql)
                    try await Self.expectLocked("enrollments", id: fixture.enrollmentIDs[0], on: sql)
                    try await Self.expectLocked("study_lifecycles", id: fixture.studyIDs[0], on: sql, column: "study_id")
                    return admission
                } catch {
                    admission.cancel()
                    throw error
                }
            }
            await #expect {
                try await pending.value
            } throws: { ($0 as? ServerError)?.eventClosure != nil }
            try await Self.expectRefusals([(fixture.studyIDs[0], fixture.consentIDs[0])], on: app)
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func failedRefusalAuditIssuesNoClosureEvidence() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            try await TaskCompletionFixture.failAudit(.studyDataRefused, on: app)
            await #expect {
                try await AuthContext.$current.withValue(Store.participant) {
                    try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                    )
                }
            } throws: { ($0 as? ServerError)?.status != .gone && ($0 as? ServerError)?.eventClosure == nil }
            try await Self.expectRefusals([], on: app)
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test(arguments: ["events", "events/batch", "record-bundles"])
    func refusalBindsTheOriginalSubmissionInEachHTTPRoute(route: String) async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()) { app, token in
            let fixture = try await Store.prepare(on: app)
            for study in fixture.studyIDs {
                try await StudyLifecycleFixture.closeDataCollection(study, on: app.db)
            }
            let count = route == "events" ? 1 : 2
            let submissions = try (1...count).map {
                try ClinicalEventBatchTests.submission(
                    LocalPointEventFixture.bytes(source: fixture.source, sequence: UInt64($0), recordID: "closed-\($0)"), fixture: fixture
                )
            }
            try await Self.expectHTTPRefusals(route: route, submissions: submissions, fixture: fixture, on: app, token: token)
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            let targets = Array(zip(fixture.studyIDs, fixture.consentIDs))
            try await Self.expectRefusals(Array(repeating: targets, count: count).flatMap { $0 }, on: app)
        }
    }

    /// The consent of the open study does not cover the second output. No later attempt can succeed, so the device gets the
    /// same proof as for closed studies only.
    @Test
    func openStudyThatCannotAdmitTheRecordAloneEndsIt() async throws {
        try await TestApp.withApp { app, _ in
            let requirements = try [CollectionObservationProfile.heartRate, .bodyWeight].map {
                try CollectionRequirement(
                    profile: $0.rawValue, sourceKind: .participantApp, sourceTypeIdentifier: #require($0.nativeSourceTypeIdentifier)
                )
            }
            let fixture = try await Store.prepare(on: app, requirements: [requirements, [requirements[0]]])
            let event = try Self.twoOutputEvent(source: fixture.source, second: .bodyWeight)
            let targets = [
                ClinicalEventTarget(consentID: fixture.consentIDs[0], outputFullURLs: [event.outputs[1].fullURL]),
                ClinicalEventTarget(consentID: fixture.consentIDs[1], outputFullURLs: [event.outputs[0].fullURL])
            ]
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            let binding = try CollectionClosedRefusal.binding(
                event, sourceID: fixture.source.id, installation: fixture.installation, targets: targets
            )
            await AuthContext.$current.withValue(Store.participant) {
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: targets, installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status == .gone && ($0 as? ServerError)?.eventClosure == binding }
            }
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            try await Self.expectRefusals([(fixture.studyIDs[0], fixture.consentIDs[0])], on: app)
        }
    }

    /// The consent of the open study covers both outputs, so its record is kept. Only the output it targets is granted, and
    /// the closed study receives nothing.
    @Test
    func openStudyThatCoversTheRecordReceivesItsOwnOutputOnly() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Self.twoOutputEvent(source: fixture.source)
            let targets = zip(fixture.consentIDs, event.outputs).map { consent, output in
                ClinicalEventTarget(consentID: consent, outputFullURLs: [output.fullURL])
            }
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            _ = try await AuthContext.$current.withValue(Store.participant) {
                try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: targets, installation: fixture.installation
                )
            }
            try await Store.expectRows(events: 1, nodes: 3, facts: 2, grants: 1, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let grant = try #require(await sql.raw("""
                SELECT g.consent_id, n.full_url FROM study_data_grants g JOIN clinical_event_nodes n ON n.id = g.node_id
                """)
                .first())
            #expect(try grant.decode(column: "consent_id", as: UUID.self) == fixture.consentIDs[1])
            #expect(try grant.decode(column: "full_url", as: String.self) == event.outputs[1].fullURL)
            try await Self.expectRefusals([(fixture.studyIDs[0], fixture.consentIDs[0])], on: app)
        }
    }

    /// Withdrawal stays an immediate stop: the upload is refused as before, without a closure refusal.
    @Test
    func uploadAfterWithdrawalStaysRefused() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Store.prepare(on: app)
            let event = try Store.event(source: fixture.source)
            try await AuthContext.$current.withValue(Store.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status == .forbidden }
            }
            try await Store.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            try await Self.expectRefusals([], on: app)
        }
    }
}


extension CollectionClosureTests {
    private static func waitForRefusalAudit(on sql: any SQLDatabase) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            let waiting = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE NOT granted AND relation = 'audit_events'::regclass
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid)) LIMIT 1
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "The refusal did not wait for the audit write")
    }

    private static func expectLocked(_ table: String, id: UUID, on sql: any SQLDatabase, column: String = "id") async throws {
        try await sql.raw("SAVEPOINT lock_probe").run()
        await #expect {
            try await sql.raw("SELECT 1 FROM \(ident: table) WHERE \(ident: column) = \(bind: id) FOR UPDATE NOWAIT").first()
        } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "55P03" }
        try await sql.raw("ROLLBACK TO SAVEPOINT lock_probe").run()
        try await sql.raw("RELEASE SAVEPOINT lock_probe").run()
    }

    private static func expectHTTPRefusals(
        route: String, submissions: [Components.Schemas.EventSubmission], fixture: Store.Fixture, on app: Application, token: String?
    ) async throws {
        let expectedBindings = try submissions.map { submission in
            let commitment = try EventSubmissionCommitment(
                sourceID: fixture.source.id,
                originalBytes: #require(Data(base64Encoded: submission.eventBase64)),
                targets: submission.targets.map { try $0.domainTarget }
            )
            return commitment.closureBinding(installationID: fixture.installationID)
        }
        let path = "\(apiBasePath)/participant/sources/\(fixture.source.id)/\(route)"
        try await app.test(.POST, path, beforeRequest: { request in
            request.bearerAuth(token)
            request.sourceInstallation(fixture.installationID)
            switch route {
            case "events": try request.encodeJSONBody(submissions[0])
            case "events/batch": try request.encodeJSONBody(Components.Schemas.EventBatchSubmission(events: submissions))
            default: try request.encodeJSONBody(ClinicalRecordBundleTests.bundle(submissions, sourceID: fixture.source.id))
            }
        }) { response in
            let problems: [Components.Schemas.ProblemDetails]
            if route == "events" {
                try #require(response.status == .gone)
                #expect(response.headers.first(name: .cacheControl) == "no-store")
                problems = [try JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: Data(response.body.readableBytesView))]
            } else {
                try #require(response.status == .ok)
                let results = try response.content.decode([Components.Schemas.EventBatchResult].self)
                problems = try results.map { result in
                    guard case .ProblemDetails(let problem) = result else {
                        throw ServerError.unexpectedError
                    }
                    return problem
                }
            }
            #expect(problems.map(\.status) == Array(repeating: 410, count: submissions.count))
            #expect(try problems.map { try #require($0.eventClosure) } == expectedBindings)
        }
    }

    private static func twoOutputEvent(
        source: SourceBinding, second profile: CollectionObservationProfile = .heartRate
    ) throws -> ValidatedExchangeEvent {
        let event = try Store.event(source: source)
        let first = try #require(event.outputs.first)
        let second = ValidatedExchangeEvent.Output(
            fullURL: "urn:uuid:point-2",
            profile: profile.rawValue,
            measurementBounds: first.measurementBounds,
            sourceRecordIdentifier: first.sourceRecordIdentifier,
            sourceOutputIdentifier: .init(system: first.sourceOutputIdentifier.system, value: "second"),
            writerIdentifier: first.writerIdentifier,
            writerVersion: first.writerVersion,
            value: first.value,
            codeSystem: first.codeSystem,
            code: first.code,
            sourceTypeIdentifier: profile.nativeSourceTypeIdentifier,
            sourceRepositoryKind: first.sourceRepositoryKind
        )
        return .init(
            rawBytes: event.rawBytes,
            recorded: event.recorded,
            validatorIdentity: event.validatorIdentity,
            eventIdentifierSystem: event.eventIdentifierSystem,
            eventIdentifierValue: event.eventIdentifierValue,
            deploymentIdentifiers: event.deploymentIdentifiers,
            participants: event.participants,
            nodes: event.nodes + [.init(ordinal: event.nodes.count, fullURL: second.fullURL, resourceType: "Observation")],
            outputs: [first, second]
        )
    }

    private static func expectRefusals(_ expected: [(study: UUID, consent: UUID)], on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT study_id, target_id, target_version FROM audit_events WHERE action = 'study.data.refused'").all()
        let refusals = try rows.map { row in
            try (row.decode(column: "study_id", as: UUID.self), row.decode(column: "target_id", as: UUID.self),
                 row.decode(column: "target_version", as: String.self))
        }
        #expect(refusals.count == expected.count)
        for (consent, occurrences) in Dictionary(grouping: expected, by: \.consent) {
            let study = try #require(occurrences.first?.study)
            #expect(refusals.filter { $0.0 == study && $0.1 == consent && $0.2 == "1" }.count == occurrences.count)
        }
    }
}
