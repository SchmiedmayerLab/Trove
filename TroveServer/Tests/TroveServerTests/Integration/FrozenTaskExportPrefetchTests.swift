// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct FrozenTaskExportPrefetchTests {
    private typealias Fixture = TaskCompletionFixture

    enum Drift: CaseIterable, Sendable {
        case byteCount, study, group

        fileprivate func assignment(_ artifact: StoredArtifact, restoring: Bool) -> SQLQueryString {
            switch self {
            case .byteCount: "byte_count = \(bind: artifact.byteCount + (restoring ? 0 : 1))"
            case .study: "study_id = \(bind: restoring ? artifact.studyID : UUID())"
            case .group: "group_id = \(bind: restoring ? artifact.groupID : UUID())"
            }
        }

        fileprivate func isRejection(_ error: any Error) -> Bool {
            guard let error = error as? ServerError else {
                return false
            }
            return self == .byteCount ? error.detail == "Accepted artifact integrity check failed" : error.status == .forbidden
        }
    }

    private static func checkRetainedArtifactDrift(_ drift: Drift, storage: RecordingDownloadStorage) async throws {
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let publications = PublishedStudy.query(on: app.db).filter(\.$study.$id == assignment.study)
            let publication = try #require(await publications.first())
            let artifactID = publication.artifactID
            let artifact = try #require(await StoredArtifact.find(artifactID, on: app.db))
            let change = drift.assignment(artifact, restoring: false)
            let restore = drift.assignment(artifact, restoring: true)
            let sql = try #require(app.db as? any SQLDatabase)
            let request = UUID()
            let captureTime = Date()

            await storage.reset {
                // The fixture owns this database. Keep the returned object and the append-only publication row intact.
                let changed = try await sql.raw("""
                    UPDATE stored_artifacts SET \(change)
                    WHERE id = \(bind: artifactID) AND state = 'retained'
                    RETURNING id
                    """)
                    .first()
                try #require(changed != nil)
            }

            await #expect {
                _ = try await FrozenTaskExportTests.capture(assignment.study, at: captureTime, app: app, request: request)
            } throws: {
                drift.isRejection($0)
            }
            #expect(await storage.reads == 1)
            let jobs = try await sql.raw("SELECT id FROM study_export_jobs WHERE study_id = \(bind: assignment.study)").all()
            #expect(jobs.isEmpty)

            try await sql.raw("UPDATE stored_artifacts SET \(restore) WHERE id = \(bind: artifactID)").run()
            _ = try await FrozenTaskExportTests.capture(assignment.study, at: captureTime, app: app, request: request)
            #expect(await storage.reads == 2)
        }
    }

    private static func addOpenOccurrences(copying template: TaskOccurrenceStore.Item, count: Int, on app: Application) async throws {
        let enrollment = try template.enrollmentId.requireId()
        let publication = try template.publicationId.requireId()
        let schedule = try template.scheduleId.requireId()
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            for offset in 1...count {
                var copy = template
                copy.dueAt = try TaskOccurrenceStore.microseconds(template.dueAt.addingTimeInterval(Double(offset)))
                copy.id = TaskOccurrenceID.make(enrollment: enrollment, publication: publication, schedule: schedule, due: copy.dueAt)
                copy.version = Int64(10_000 + offset)
                let projection = try TaskOccurrenceStore.encode(copy)
                try await sql.raw("""
                    INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, cutoff_at, assigned_version, assigned_at, projection)
                    VALUES (\(bind: copy.id), \(bind: enrollment), \(bind: publication), \(bind: copy.dueAt), \(bind: copy.cutoffAt),
                        \(bind: copy.version), \(bind: copy.assignedAt), \(bind: projection))
                    """)
                    .run()
            }
        }
    }

    private static func checkSealedTaskIDs(_ job: UUID, on sql: any SQLDatabase) async throws {
        let expected = try await sql.raw("SELECT id FROM task_occurrences ORDER BY id").all()
        let members = try await sql.raw("""
            SELECT member FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'task' ORDER BY ordinal
            """)
            .all()
        let actual = try members.map { row in
            let bytes = try row.decode(column: "member", as: Data.self)
            let json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let task = try #require(json["task"] as? [String: Any])
            return try #require(task["occurrence"] as? String)
        }
        #expect(try expected.map { try $0.decode(column: "id", as: String.self) } == actual)
    }

    private static func assignAcrossPublications(app: Application, researcher: String?) async throws -> UUID {
        let assignment = try await Fixture.assign(app: app, researcher: researcher)
        try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
        let enrollment = try assignment.task.enrollmentId.requireId()
        let second = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: 2)
            let page = try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
            return try #require(page.items.first { $0.revision == 2 })
        }
        let firstID = try assignment.task.artifactId.requireId()
        let secondID = try second.artifactId.requireId()
        try #require(firstID != secondID)
        let earliest = firstID < secondID ? assignment.task : second
        // Ensure the first artifact group crosses a page boundary in either UUID order.
        try await addOpenOccurrences(copying: earliest, count: 64, on: app)
        return assignment.study
    }

    private static func checkArchives(_ objects: TaskExportObjects, custody: StudyArtifactScope, artifacts: ArtifactStore) async throws {
        let publications = try await PublishedStudy.query(on: artifacts.database).filter(\.$study.$id == custody.studyID).all()
        for publication in publications.sorted(by: { $0.artifactID > $1.artifactID }) {
            let bytes = try await objects.bytes(
                id: publication.artifactID,
                custody: custody,
                expected: (publication.bundleKey, publication.bundleDigest),
                using: artifacts
            )
            #expect(FHIRValidationClient.digest(bytes) == publication.bundleDigest)
        }
    }

    @Test
    func publicationIsFetchedOnlyOnceAcrossTaskPages() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let study = try await Self.assignAcrossPublications(app: app, researcher: researcher)
            let openedBy = TaskClock.now()
            let scope = try ExportScope(nil)
            let tasks = try await app.db.transaction { database in
                try await TaskExportMember.select(study: study, ids: nil, on: database, openedBy: openedBy, scope: scope)
            }
            let expected = tasks.sorted { ($0.instrument.artifactID, $0.occurrence) < ($1.instrument.artifactID, $1.occurrence) }
            #expect(Set(expected.map(\.instrument.artifactID)).count == 2)
            #expect(Set(expected.prefix(65).map(\.instrument.artifactID)).count == 1)
            await storage.reset()
            let artifacts = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let studyRow = try #require(await Study.find(study, on: app.db))
            let custody = StudyArtifactScope(studyID: study, groupID: studyRow.$group.id)
            let plan = try await StudyService.exportCaptureTransaction(on: app.db) { database in
                var occurrences: [String] = []
                let pauses = try await TaskExportMember.PauseHistory.load(study: study, capturedAt: openedBy, on: database)
                let plan = try await TaskExportObjects.plan { after in
                    let page = try await TaskExportMember.publicationPrefetchPage(
                        study: study, scope: scope, after: after, pauses: pauses, on: database
                    )
                    occurrences.append(contentsOf: page.members.map(\.occurrence))
                    return page
                }
                #expect(occurrences == expected.map(\.occurrence))
                #expect(await storage.reads == 0)
                return plan
            }
            let objects = try await TaskExportObjects.fetch(plan, custody: custody, using: artifacts)
            #expect(await storage.reads == 2)
            try await app.db.transaction { database in
                try await Self.checkArchives(objects, custody: custody, artifacts: .init(database: database, storage: artifacts.storage))
            }
            #expect(await storage.reads == 2)
        }
    }
}

extension FrozenTaskExportPrefetchTests {
    @Test(arguments: [false, true])
    func callerCancellationStopsPlanningInsideFluentTransaction(hasNextPage: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let (started, signalStart) = AsyncStream<Void>.makeStream()
            let (released, signalRelease) = AsyncStream<Void>.makeStream()
            let capture = Task {
                defer { signalStart.finish() }
                return try await StudyService.exportCaptureTransaction(on: app.db) { database in
                    #expect(database.inTransaction)
                    return try await TaskExportObjects.plan { after in
                        try #require(after == nil)
                        signalStart.yield(())
                        var release = released.makeAsyncIterator()
                        _ = await release.next()
                        #expect(Task.isCancelled)
                        let next = hasNextPage ? TaskExportMember.PrefetchCursor(artifactID: UUID(), occurrence: "unused") : nil
                        return .init(members: [], next: next)
                    }
                }
            }
            var start = started.makeAsyncIterator()
            try #require(await start.next() != nil)
            capture.cancel()
            signalRelease.finish()
            await #expect(throws: CancellationError.self) { try await capture.value }
        }
    }

    @Test
    func withdrawalDuringPrefetchLeavesAnUnusedArchive() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            await storage.reset {
                _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                }
            }
            let request = UUID()
            let bearer = try await FrozenTaskExportTests.exporter()
            let response = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: bearer)
            try #require(response.status == .ok)
            #expect(try FrozenStudyExportTests.manifest(response).outputCount == 0)
            #expect(await storage.reads == 1)
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try #require(await sql.raw("SELECT task_count FROM study_export_jobs WHERE request_id = \(bind: request)").first())
            #expect(try job.decode(column: "task_count", as: Int64.self) == 0)
        }
    }
}

extension FrozenTaskExportPrefetchTests {
    @Test
    func captureSealsMoreThanOneThousandOpenedTasks() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await Self.addOpenOccurrences(copying: assignment.task, count: 1_001, on: app)
            await storage.reset()
            let bearer = try await FrozenTaskExportTests.exporter()
            let request = UUID()
            let response = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: bearer)
            try #require(response.status == .ok)
            let manifest = try FrozenStudyExportTests.manifest(response)
            #expect(manifest.outputCount > 1_000)
            let id = try manifest.id.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            let sealed = try #require(try await sql.raw("SELECT task_count FROM study_export_jobs WHERE id = \(bind: id)").first())
            #expect(try sealed.decode(column: "task_count", as: Int64.self) == Int64(manifest.outputCount))
            try await Self.checkSealedTaskIDs(id, on: sql)
            #expect(await storage.reads == 1)
            let replay = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: bearer)
            try #require(replay.status == .ok)
            #expect(try FrozenStudyExportTests.manifest(replay) == manifest)
            #expect(await storage.reads == 1)
        }
    }

    @Test
    func newlyEligibleArchiveDuringPrefetchRequiresRetry() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await FrozenTaskExportTests.exporter()
            let request = UUID()
            await storage.reset {
                try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
                _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await ClinicalEventStoreTests.acceptConsent(enrollmentID: assignment.task.enrollmentId.requireId(), on: app, revision: 2)
                }
            }
            let first = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: exporter)
            #expect(first.status == .conflict)
            let sql = try #require(app.db as? any SQLDatabase)
            let stored = try await sql.raw("SELECT id FROM study_export_jobs WHERE request_id = \(bind: request)").first()
            #expect(stored == nil)
            await storage.reset()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter, request: request)
            #expect(await storage.reads == 2)
            let replay = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter, request: request)
            #expect(replay == path)
            #expect(await storage.reads == 2)
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: exporter)
            #expect(export.members.filter { $0.kind == .definitions }.map(\.publicationRevisions) == [[1], [2]])
        }
    }

    @Test(arguments: Drift.allCases)
    func captureRechecksRetainedArtifactAfterValidPrefetch(drift: Drift) async throws {
        guard let rawPort = Environment.get("TROVE_TEST_S3_PORT") else {
            try await Self.checkRetainedArtifactDrift(drift, storage: RecordingDownloadStorage())
            return
        }
        let port = try #require(Int(rawPort))
        try #require((1024...65535).contains(port))
        let configuration = S3ObjectStorageConfiguration(
            endpoint: "http://127.0.0.1:\(port)",
            accessKeyId: "trove_test",
            secretAccessKey: "trove_test",
            bucket: "trove-prefetch-test-\(UUID().uuidString.lowercased())",
            region: "us-east-1"
        )
        try await TestApp.withS3Storage(configuration: configuration) { provider in
            try await provider.ensureBucketExists()
            try await Self.checkRetainedArtifactDrift(drift, storage: RecordingDownloadStorage(storage: provider))
        }
    }

    @Test
    func publishedBundleDigestCannotBeChanged() async throws {
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let publication = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study.requireId())
            let id = try publication.requireId()
            let originalDigest = publication.bundleDigest
            let replacement = String(repeating: originalDigest.hasPrefix("a") ? "b" : "a", count: 64)
            let sql = try #require(app.db as? any SQLDatabase)

            await #expect {
                try await sql.raw("UPDATE published_studies SET bundle_digest = \(bind: replacement) WHERE id = \(bind: id)").run()
            } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            #expect(try await PublishedStudy.find(id, on: app.db)?.bundleDigest == originalDigest)
        }
    }

    @Test
    func captureRejectsPublicationBytesWithWrongDigest() async throws {
        let storage = RecordingDownloadStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let exporter = try await FrozenTaskExportTests.exporter()
            let publishedStudy = PublishedStudy.query(on: app.db).filter(\.$study.$id == assignment.study)
            let publication = try #require(await publishedStudy.first())
            let key = publication.bundleKey
            let purpose = ArtifactReference.Purpose.publication
            let bytes = try await storage.downloadBuffered(key: key, maximumBytes: purpose.maximumBytes)
            var corrupted = bytes
            corrupted[corrupted.startIndex] ^= 1
            try await storage.uploadBuffered(data: corrupted, key: key, contentType: purpose.contentType)

            let request = UUID()
            let failed = try await FrozenStudyExportTests.create(study: assignment.study, request: request, app: app, bearer: exporter)
            #expect(failed.status == .internalServerError)
            let sql = try #require(app.db as? any SQLDatabase)
            let stored = try await sql.raw("SELECT id FROM study_export_jobs WHERE request_id = \(bind: request)").first()
            #expect(stored == nil)

            try await storage.uploadBuffered(data: bytes, key: key, contentType: purpose.contentType)
            _ = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: exporter, request: request)
        }
    }
}
