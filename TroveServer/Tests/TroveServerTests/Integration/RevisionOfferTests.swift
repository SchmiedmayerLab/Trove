// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import SQLKit
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


struct RevisionOfferTests {
    private typealias Fixture = TaskCompletionFixture

    private static var daily: PublishedTaskSchedule {
        PublishedTaskSchedule(
            schedule: .init(
                id: UUID(),
                componentId: UUID(),
                scheduleDefinition: .repeated(.daily(hour: 12), offset: .init(day: 1)),
                completionPolicy: .sameDayAfterStart,
                notifications: .disabled
            ),
            questionnaireSHA256: String(repeating: "a", count: 64),
            language: "en-US",
            administrationLanguages: ["en-US"],
            questionnaireCanonical: "https://example.test/fhir/Questionnaire/synthetic|1.0.0"
        )
    }

    /// Publishing and reading revision 3 leave revision 2, its assignments and the enrollment version unchanged.
    @Test
    func discoveryLeavesTheAdoptedRevisionAndItsTasksUnchanged() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let id = fixture.enrollmentIDs[0]
            let studyID = fixture.studyIDs[0]
            let second = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 2, taskSchedules: [Self.daily])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let first = try await service.revisionOffer(enrollmentID: id)
                #expect(first.currentRevision == 1 && first.offeredRevision == 2 && first.reconsentRequired && first.eligibility == .eligible)
                #expect(first.capabilities == .init(
                    definitionSchemaVersion: second.definitionSchemaVersion, executionCapability: second.executionCapability
                ))
                _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app, revision: 2)
                let snapshot = try await service.taskPage(enrollmentID: id, cursor: nil, limit: 100)
                try #require(!snapshot.items.isEmpty)
                let adopted = try #require(try await Enrollment.find(id, on: app.db))
                let none = try await service.revisionOffer(enrollmentID: id)
                #expect(none.currentRevision == 2 && none.offeredRevision == nil && !none.reconsentRequired)
                #expect(none.eligibility == nil && none.capabilities == nil && none.publishedAt == nil)
                #expect(none.enrollmentStateVersion == adopted.stateVersion)
                #expect(none.enrollmentETag == EnrollmentStateTag.make(enrollmentID: id, version: adopted.stateVersion))

                try await Self.checkDiscovery(enrollment: id, study: studyID, snapshot: snapshot, adopted: adopted, on: app)
            }
        }
    }

    /// The offer reports unmet criteria and missing invitation evidence, and a closed enrollment has no offer.
    @Test(arguments: [false, true])
    func offerReportsEligibilityAndClosedEnrollmentsHaveNone(withdrawn: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            let id = fixture.enrollmentIDs[0]
            let studyID = fixture.studyIDs[0]
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 2, participationCriterion: .any([]))
                let criterion = try await service.revisionOffer(enrollmentID: id)
                #expect(criterion.eligibility == .participationCriteriaNotMet && criterion.offeredRevision == nil)
                try await PublishedStudyFixtures.createPublishedStudy(
                    on: app.db, studyId: studyID, revision: 3, enrollmentCondition: .requiresInvitationCode
                )
                let invitation = try await service.revisionOffer(enrollmentID: id)
                #expect(invitation.eligibility == .invitationRequired && invitation.offeredRevision == nil)
                #expect(invitation.offeredBundleSha256 == nil && invitation.capabilities == nil)
                #expect(invitation.publishedAt == nil && !invitation.reconsentRequired)
                if withdrawn {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: id)
                } else {
                    let enrollment = try #require(try await Enrollment.find(id, on: app.db))
                    enrollment.endsAt = Date(timeIntervalSinceNow: -60)
                    try await enrollment.save(on: app.db)
                }
                let closed = try await service.revisionOffer(enrollmentID: id)
                #expect(closed.currentRevision == 1 && closed.currentBundleSha256 == invitation.currentBundleSha256)
                #expect(closed.offeredRevision == nil && closed.offeredBundleSha256 == nil && !closed.reconsentRequired)
                #expect(closed.eligibility == nil)
                #expect(await Fixture.refuses(.conflict) {
                    try await service.getPresentation(enrollmentId: id, locale: "en-US", revision: 3)
                })
            }
        }
    }

    @Test(arguments: [3, 35])
    func offersLatestEligibleRevisionAfterSkippingNewerIneligibleRevisions(latest: Int) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            let id = fixture.enrollmentIDs[0]
            let studyID = fixture.studyIDs[0]
            let eligible = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 2)
            for revision in 3...latest {
                try await PublishedStudyFixtures.createPublishedStudy(
                    on: app.db, studyId: studyID, revision: revision, participationCriterion: .any([])
                )
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let offer = try await app.grove[ConsentService.self].revisionOffer(enrollmentID: id)
                #expect(offer.currentRevision == 1 && offer.offeredRevision == 2)
                #expect(offer.offeredBundleSha256 == eligible.bundleDigest && offer.eligibility == .eligible)
                #expect(offer.reconsentRequired && offer.capabilities?.executionCapability == eligible.executionCapability)
            }
        }
    }

    /// Ineligible, incapable and stale adoption attempts leave the revision, its assignments, the consent history, the
    /// collection reconciliations, staged evidence and the audit trail unchanged.
    @Test
    func refusedAdoptionHasNoTaskSideEffects() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let id = fixture.enrollmentIDs[0]
            let studyID = fixture.studyIDs[0]
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 2, taskSchedules: [Self.daily])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app, revision: 2)
                let snapshot = try await service.taskPage(enrollmentID: id, cursor: nil, limit: 100)
                try #require(!snapshot.items.isEmpty && snapshot.checkpoint != nil)
                try await PublishedStudyFixtures.createPublishedStudy(
                    on: app.db, studyId: studyID, revision: 3, participationCriterion: .any([]), taskSchedules: [Self.daily]
                )
                let beforeIneligible = try await Self.state(id, on: app)
                #expect(await Fixture.refuses(.forbidden) {
                    try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app, revision: 3)
                })
                #expect(try await Self.state(id, on: app) == beforeIneligible)
                try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 4, taskSchedules: [Self.daily])
                let before = try await Self.state(id, on: app)
                #expect(await Fixture.refuses(.preconditionFailed) { try await Self.consent(id, revision: 4, on: app, staleBy: 1) })
                #expect(try await Self.state(id, on: app) == before)
                let stale = try await service.revisionOffer(enrollmentID: id)
                #expect(stale.currentRevision == 2 && stale.enrollmentStateVersion == before.version)
                let other = Components.Schemas.ClientCapabilities(definitionSchemaVersions: ["99.0.0"], executionCapabilities: ["other"])
                for capabilities in [nil, other] {
                    #expect(await Fixture.refuses(.conflict) { try await Self.consent(id, revision: 4, on: app, capabilities: capabilities) })
                    #expect(try await Self.state(id, on: app) == before)
                }
                #expect(try await service.revisionOffer(enrollmentID: id).offeredRevision == 4)
            }
        }
    }

    /// Adoption replaces open assignments in sync. A confirmed session can still finish under its original consent.
    @Test
    func adoptionKeepsAConfirmedSessionUnderItsConsent() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            let task = assignment.task
            try #require(task.dueAt > Date())
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let enrollment = try task.enrollmentId.requireId()
                let service = app.grove[ConsentService.self]
                let session = try await Fixture.start(task, on: app)
                let consent = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
                let delta = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
                #expect(delta.invalidated.contains(task.id))
                let replacement = try #require(delta.items.first { $0.scheduleId == task.scheduleId && $0.dueAt == task.dueAt })
                #expect(replacement.revision == consent.revision && replacement.id != task.id)

                let confirmed = try await service.startTaskSession(
                    task: task.id,
                    tag: "\"\(task.version)\"",
                    session: session.id.requireId(),
                    language: session.language,
                    startedAt: session.startedAt
                )
                #expect(confirmed == session)
                let receipt = try await Fixture.complete(task.id, session: confirmed, bytes: Fixture.response(for: confirmed), on: app)
                #expect(UUID(uuidString: receipt.consentId) == assignment.consent && receipt.revision == task.revision)
            }
        }
    }

    /// The route serves only the owner's enrollment, uncached.
    @Test
    func routeServesOnlyTheOwner() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant")) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: fixture.studyIDs[0], revision: 2)
            let path = "\(apiBasePath)/participant/enrollments/\(fixture.enrollmentIDs[0])/revision-offers"
            let owned = try await app.sendRequest(.GET, path) { $0.bearerAuth(bearer) }
            try #require(owned.status == .ok)
            #expect(owned.headers.first(name: .cacheControl) == "no-store")
            let offer = try Fixture.decode(Components.Schemas.RevisionOffer.self, from: owned)
            #expect(offer.enrollmentId == fixture.enrollmentIDs[0].uuidString.lowercased() && offer.offeredRevision == 2)
            _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "foreign-participant")
            let other = try await Fixture.token(subject: "foreign-participant")
            let foreign = try await app.sendRequest(.GET, path) { $0.bearerAuth(other) }
            #expect(foreign.status == .notFound)
            #expect(!foreign.body.string.contains(offer.currentBundleSha256))
            let studyID = fixture.studyIDs[0]
            let archive = try await app.sendRequest(.GET, "\(apiBasePath)/participant/studies/\(studyID)/2/bundle") { $0.bearerAuth(other) }
            #expect(archive.status == .notFound)
        }
    }
}


extension RevisionOfferTests {
    private struct PersistedState: Equatable {
        let revision: Int
        let version: Int64
        let closureBase: Int64?
        let tasks: [TaskState]
        let cursors: Set<UUID>
        let counts: [String: Int]
    }

    private struct TaskState: Equatable {
        let id: String
        let dueAt: Date
        let cutoffAt: Date?
        let assignedVersion: Int64
        let invalidatedVersion: Int64?
        let invalidatedAt: Date?
        let projection: String
    }

    private static func checkDiscovery(
        enrollment id: UUID, study: UUID, snapshot: Components.Schemas.ParticipantTaskPage, adopted: Enrollment, on app: Application
    ) async throws {
        let service = app.grove[ConsentService.self]
        let checkpoint = try #require(snapshot.checkpoint.flatMap(UUID.init(uuidString:)))
        let third = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 3)
        let audits = try await Fixture.count("audit_events", on: app)
        let offered = try await service.revisionOffer(enrollmentID: id)
        let published = try await PublishedStudy.find(third.requireID(), on: app.db)?.createdAt
        #expect(offered.currentRevision == 2 && offered.offeredRevision == 3 && offered.publishedAt == published)
        #expect(offered.enrollmentStateVersion == adopted.stateVersion)
        #expect(try await Fixture.count("audit_events", on: app) == audits)
        let delta = try await service.taskPage(enrollmentID: id, cursor: checkpoint, limit: 100)
        #expect(delta.invalidated.isEmpty && delta.items.allSatisfy { $0.revision == 2 })
        let unchanged = try #require(try await Enrollment.find(id, on: app.db))
        #expect(unchanged.currentRevision == 2 && unchanged.stateVersion == adopted.stateVersion)
        let current = try await service.taskPage(enrollmentID: id, cursor: nil, limit: 100).items
        #expect(Set(snapshot.items.map(\.id)).isSubset(of: Set(current.map(\.id))) && current.allSatisfy { $0.revision == 2 })

        _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app, revision: 3)
        let afterAdoption = try await service.revisionOffer(enrollmentID: id)
        #expect(afterAdoption.currentRevision == 3 && afterAdoption.offeredRevision == nil)
    }

    /// Reads persisted state without the reconciliation, cursor writes and audit that a task page performs.
    private static func state(_ id: UUID, on app: Application) async throws -> PersistedState {
        let enrollment = try #require(try await Enrollment.find(id, on: app.db))
        let sql = try #require(app.db as? any SQLDatabase)
        let tasks = try await sql.raw(
            """
            SELECT id, due_at, cutoff_at, assigned_version, invalidated_version, invalidated_at, projection
            FROM task_occurrences
            WHERE enrollment_id = \(bind: id) ORDER BY id
            """
        )
            .all()
            .map { row in
                try TaskState(
                    id: row.decode(column: "id", as: String.self),
                    dueAt: row.decode(column: "due_at", as: Date.self),
                    cutoffAt: row.decode(column: "cutoff_at", as: Date?.self),
                    assignedVersion: row.decode(column: "assigned_version", as: Int64.self),
                    invalidatedVersion: row.decode(column: "invalidated_version", as: Int64?.self),
                    invalidatedAt: row.decode(column: "invalidated_at", as: Date?.self),
                    projection: row.decode(column: "projection", as: String.self)
                )
            }
        let cursors = try await sql.raw("SELECT id FROM task_sync_cursors WHERE enrollment_id = \(bind: id)")
            .all()
            .map { try $0.decode(column: "id", as: UUID.self) }
        var counts: [String: Int] = [:]
        for table in ["enrollment_consents", "audit_events", "stored_artifacts", "native_collection_reconciliations"] {
            counts[table] = try await Fixture.count(table, on: app)
        }
        return .init(
            revision: enrollment.currentRevision,
            version: enrollment.stateVersion,
            closureBase: enrollment.taskClosureBase,
            tasks: tasks,
            cursors: Set(cursors),
            counts: counts
        )
    }

    private static func consent(
        _ id: UUID,
        revision: Int,
        on app: Application,
        staleBy: Int64 = 0,
        capabilities: Components.Schemas.ClientCapabilities? = ConsentRequestFixtures.capabilities
    ) async throws -> EnrollmentConsent {
        let service = app.grove[ConsentService.self]
        let (presentation, version) = try await service.getPresentation(enrollmentId: id, locale: "en-US", revision: revision)
        let digest = try await ConsentRequestFixtures.bundleDigest(on: app.db, enrollmentID: id, revision: revision)
        return try await service.createConsent(
            enrollmentId: id,
            commandID: UUID(),
            expectedEnrollmentVersion: version - staleBy,
            reviewedRevision: revision,
            presentationProof: .init(presentationID: presentation.presentationID, locale: presentation.locale, digest: presentation.digest),
            userResponses: .init(toggles: ["agree": true]),
            pdfData: Data("%PDF-1.4 Synthetic consent evidence".utf8),
            reviewedBundleDigest: digest,
            clientCapabilities: capabilities
        )
    }
}
