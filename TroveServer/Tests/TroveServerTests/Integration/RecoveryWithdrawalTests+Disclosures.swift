// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveStudyDefinition
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


extension RecoveryWithdrawalTests {
    private static func withWithdrawalStore(
        committed: Bool = false,
        storage: any ObjectStorageProvider = InMemoryObjectStorageProvider(),
        _ body: @escaping @Sendable (Application, RecoveryGateRepository) async throws -> Void
    ) async throws {
        let fixture = RecoveryGateTests.Fixture()
        let store = RecoveryMembershipServiceTests.Store()
        let principal = UUID()
        await store.refuse(committed ? "results" : "reservations")
        try await TestApp.withApp(storageProvider: storage, membershipRecovery: { app in
            try .active(RecoveryMembershipRuntime(
                gates: fixture.repository(for: app),
                store: store,
                epochStarts: [.init(epoch: 1, firstSequence: 1)],
                principal: { actor, _ in
                    guard actor == ClinicalEventStoreTests.participant.auditContext.actor else { throw RecoveryGateError.mismatch }
                    return principal
                }
            ))
        }) { app, _ in
            let gates = try fixture.repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await body(app, gates)
            }
        }
    }

    private static func pend(_ id: UUID, gates: RecoveryGateRepository, on app: Application) async throws {
        await #expect(throws: RecoveryJournalError.writeUnconfirmed) {
            try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: id)
        }
        try #require(try await gates.pendingWithdrawal(id) != nil)
    }

    @Test
    func pendingWithdrawalBlocksResearcherTaskPageBeforeDisclosureAudit() async throws {
        try await Self.withWithdrawalStore { app, gates in
            let data = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let study = data.studyIDs[0]
            let id = data.enrollmentIDs[0]
            let daily = ParticipantTaskTests.plan(.repeated(.daily(hour: 12), offset: .init(day: 1)))
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study, revision: 2, taskSchedules: [daily])
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app, revision: 2)
            let reader = ClinicalEventStoreTests.researcher
            try await TeamFixtures.grant(["/Test Group/researcher", "/Test Group/data-reader"], on: app.db, to: reader.subject)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(reader) {
                let page = try await service.taskPage(studyID: study, after: nil, limit: 1)
                try #require(page.items.count == 1)
            }
            try await Self.pend(id, gates: gates, on: app)
            try await AuthContext.$current.withValue(reader) {
                await #expect(throws: RecoveryGateError.pending) {
                    try await service.taskPage(studyID: study, after: nil, limit: 1)
                }
                let sibling = try await service.taskPage(studyID: data.studyIDs[1], after: nil, limit: 1)
                #expect(sibling.items.isEmpty)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("""
                SELECT id FROM audit_events WHERE action = \(bind: AuditEvent.Action.tasksDisclosure.rawValue) AND target_id = \(bind: study)
                """)
                .all().count == 1)
        }
    }

    @Test
    func pendingWithdrawalBlocksAmendmentsButPreservesConsentEvidence() async throws {
        try await Self.withWithdrawalStore { app, gates in
            let data = try await ClinicalEventStoreTests.prepare(on: app)
            let id = data.enrollmentIDs[0]
            let service = app.grove[ConsentService.self]
            try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: data.studyIDs[0])
            let offer = try await service.revisionOffer(enrollmentID: id)
            try #require(offer.offeredRevision == 2 && offer.reconsentRequired)
            _ = try await service.getPresentation(enrollmentId: id, locale: "en-US", revision: 2)
            try await Self.pend(id, gates: gates, on: app)
            await #expect(throws: RecoveryGateError.pending) {
                try await service.getPresentation(enrollmentId: id, locale: "en-US", revision: 2)
            }
            await #expect(throws: RecoveryGateError.pending) {
                try await service.revisionOffer(enrollmentID: id)
            }
            let records = try await service.listConsents(enrollmentId: id)
            #expect(try records.map { try $0.requireID() } == [data.consentIDs[0]])
            let pdf = try await service.getConsentPDF(enrollmentId: id, consentId: data.consentIDs[0])
            #expect(pdf == Data("%PDF-1.4 Synthetic consent evidence".utf8))
            _ = try await service.getPresentation(enrollmentId: data.enrollmentIDs[1], locale: "en-US")
            _ = try await service.revisionOffer(enrollmentID: data.enrollmentIDs[1])
        }
    }
}


extension RecoveryWithdrawalTests {
    private static func providerEnrollment(registration: ProviderRegistration, token: String, on app: Application) async throws -> Enrollment {
        let group = try await GroupFixtures.createGroup(on: app.db, name: "Second group")
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireID())
        let id = try study.requireID()
        let requirement = CollectionRequirement(
            profile: token == "getmeas:1" ? CollectionObservationProfile.bodyWeight.rawValue : CollectionObservationProfile.heartRate.rawValue,
            sourceKind: .serverWorker,
            providerRegistrationID: registration.id,
            sourceTypeIdentifier: token
        )
        try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: id, collectionRequirements: [requirement])
        let enrollment = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: id, invitationCode: nil)
        _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment.requireID(), on: app)
        return enrollment
    }

    private static func assertBlocked(
        _ enrollment: Enrollment, registration: ProviderRegistration, token: String, now: Date, on app: Application
    ) async {
        await #expect(throws: RecoveryGateError.pending) {
            try await app.db.transaction { transaction in
                let participant = enrollment.$participant.id
                try await ProviderSQL.lockParticipant(participant, on: transaction)
                let approved = try await ProviderRegistrationStore.requireApproved(registration.id, on: transaction, lock: true)
                return try await ProviderDemandStore.load(
                    participantID: participant,
                    registration: approved.configuration,
                    sourceToken: token,
                    asOf: now,
                    purpose: .acquisition,
                    on: transaction
                )
            }
        }
    }

    @Test(arguments: [false, true])
    func pendingWithdrawalFencesOnlyMatchingProviderRoute(otherRegistration: Bool) async throws {
        try await Self.withWithdrawalStore { app, gates in
            let authorization = ProviderFixture.Authorization()
            let registration = try ProviderFixture.registration()
            let prepared = try await ProviderIngestionFixture.prepare(
                on: app,
                authorization: authorization,
                registration: registration,
                recovery: app.grove[ParticipantEnrollmentService.self].recovery
            )
            let blocked = try otherRegistration ? ProviderFixture.registration() : registration
            let token = otherRegistration ? "getmeas:1" : "getmeas:11"
            if otherRegistration {
                try await ProviderRegistrationStore(database: app.db).configure(
                    blocked, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
                )
            }
            let enrollment = try await Self.providerEnrollment(registration: blocked, token: token, on: app)
            try await Self.pend(enrollment.requireID(), gates: gates, on: app)
            let now = Date().addingTimeInterval(30)
            await Self.assertBlocked(enrollment, registration: blocked, token: token, now: now, on: app)
            let worker = try ProviderIngestionFixture.worker(
                on: app,
                prepared: prepared,
                authorization: authorization,
                upstream: .init(measuredAt: now),
                validator: ClinicalEventBatchTests.validator()
            )
            let dispatch = try #require(try await worker.prepare(connectionID: prepared.connection.id, sourceToken: "getmeas:1", now: now))
            let authorized = try await app.db.transaction { try await dispatch.authority.lock(on: $0, now: now) }
            let consents = try await EnrollmentConsent.query(on: app.db).filter(\.$enrollment.$id ~~ prepared.enrollmentIDs).all()
            let expected = try Set(consents.map { try $0.requireID() })
            #expect(expected.count == prepared.enrollmentIDs.count)
            #expect(Set(authorized.demands.map(\.consentID)) == expected)
        }
    }
}


extension RecoveryWithdrawalTests {
    private struct Submission: Sendable {
        let id: UUID
        let commandID = UUID()
        let version: Int64
        let revision: Int
        let proof: ConsentPresentationProof
        let digest: String?

        init(id: UUID, revision: Int, on app: Application) async throws {
            let service = app.grove[ConsentService.self]
            let (presentation, version) = try await service.getPresentation(enrollmentId: id, locale: "en-US", revision: revision)
            self.id = id
            self.version = version
            self.revision = revision
            proof = .init(presentationID: presentation.presentationID, locale: presentation.locale, digest: presentation.digest)
            digest = try await ConsentRequestFixtures.bundleDigest(on: app.db, enrollmentID: id, revision: revision)
        }

        func submit(on app: Application, changed: Bool = false) async throws -> EnrollmentConsent {
            try await app.grove[ConsentService.self].createConsent(
                enrollmentId: id,
                commandID: commandID,
                expectedEnrollmentVersion: version,
                reviewedRevision: revision,
                presentationProof: proof,
                userResponses: .init(toggles: ["agree": true]),
                pdfData: Data((changed ? "%PDF-1.4 changed" : "%PDF-1.4 original").utf8),
                reviewedBundleDigest: digest,
                clientCapabilities: ConsentRequestFixtures.capabilities
            )
        }
    }

    private static func checkReceipt(_ receipt: EnrollmentConsent, id: UUID, on app: Application) async throws {
        let rows = try await EnrollmentConsent.query(on: app.db).filter(\.$enrollment.$id == id).all()
        let receiptID = try receipt.requireID()
        #expect(try rows.map { try $0.requireID() } == [receiptID])
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await sql.raw("""
            SELECT id FROM audit_events WHERE action = \(bind: AuditEvent.Action.consentRecordsDisclosure.rawValue)
                AND target_id = \(bind: receiptID) AND outcome = 'disclosure_intent'
            """)
            .all().count == 1)
    }

    @Test(arguments: [false, true])
    func pendingWithdrawalAllowsOnlyExactAuditedConsentReplay(committed: Bool) async throws {
        let storage = RecordingDownloadStorage()
        try await Self.withWithdrawalStore(committed: committed, storage: storage) { app, gates in
            let data = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let id = data.enrollmentIDs[0]
            let first = try await Submission(id: id, revision: 1, on: app)
            let accepted = try await first.submit(on: app)
            try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: data.studyIDs[0])
            let amendment = try await Submission(id: id, revision: 2, on: app)
            try await Self.pend(id, gates: gates, on: app)
            let pending = try #require(try await gates.pendingWithdrawal(id))
            #expect((pending.outbox != nil) == committed)
            let before = try #require(try await Enrollment.find(id, on: app.db))
            #expect((before.withdrawnAt != nil) == committed)
            await storage.beforeNextUpload {}
            let replay = try await first.submit(on: app)
            #expect(replay.id == accepted.id && replay.artifactID == accepted.artifactID)
            #expect(replay.acceptedEnrollmentVersion == accepted.acceptedEnrollmentVersion)
            await #expect {
                try await first.submit(on: app, changed: true)
            } throws: { ($0 as? TroveServer.ServerError)?.status.code == 409 }
            await #expect(throws: RecoveryGateError.pending) {
                try await amendment.submit(on: app)
            }
            try await Self.checkReceipt(accepted, id: id, on: app)
            try await TaskCompletionFixture.failAudit(.consentRecordsDisclosure, on: app)
            await #expect(throws: (any Error).self) { try await first.submit(on: app) }
            #expect(await storage.hasPendingUploadAction)
            #expect(try await Enrollment.find(id, on: app.db)?.stateVersion == before.stateVersion)
        }
    }

    @Test(arguments: [false, true])
    func pendingWithdrawalRechecksConsentReceiptAfterUpload(committed: Bool) async throws {
        let storage = RecordingDownloadStorage()
        try await Self.withWithdrawalStore(committed: committed, storage: storage) { app, gates in
            let data = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 0)
            let id = data.enrollmentIDs[0]
            let submission = try await Submission(id: id, revision: 1, on: app)
            await storage.beforeNextUpload {
                _ = try await submission.submit(on: app)
                try await Self.pend(id, gates: gates, on: app)
            }
            let replay = try await submission.submit(on: app)
            try await Self.checkReceipt(replay, id: id, on: app)
        }
    }
}


extension RecoveryWithdrawalTests {
    @Test(arguments: [false, true])
    func withdrawalDuringConsentUploadBlocksNewAdmission(committed: Bool) async throws {
        let storage = RecordingDownloadStorage()
        try await Self.withWithdrawalStore(committed: committed, storage: storage) { app, gates in
            let data = try await ClinicalEventStoreTests.prepare(on: app)
            let id = data.enrollmentIDs[0]
            try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: data.studyIDs[0])
            let amendment = try await Submission(id: id, revision: 2, on: app)
            await storage.beforeNextUpload {
                try await Self.pend(id, gates: gates, on: app)
            }
            await #expect(throws: RecoveryGateError.pending) {
                try await amendment.submit(on: app)
            }
            let rows = try await EnrollmentConsent.query(on: app.db).filter(\.$enrollment.$id == id).all()
            #expect(try rows.map { try $0.requireID() } == [data.consentIDs[0]])
            #expect(try await Enrollment.find(id, on: app.db)?.currentRevision == 1)
        }
    }
}
