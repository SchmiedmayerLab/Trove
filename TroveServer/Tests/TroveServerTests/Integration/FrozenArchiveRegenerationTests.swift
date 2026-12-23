// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct FrozenArchiveRegenerationTests {
    struct Rendered: Sendable {
        let descriptor: StudyExportArchiveStorage.Descriptor
        let index: [Data]
    }

    private enum Rollback: Error {
        case rendered(Rendered)
    }

    enum Renderer {
        case completeRecord
        case paged
    }

    /// Renders a clinical-only capture into storage, then rolls back the lease, ready row and index.
    static func renderAndRollBack(study: UUID, job: UUID, renderer: Renderer, app: Application) async throws -> Rendered {
        let service = app.grove[StudyService.self]
        let storage = app.grove[ObjectStorageService.self]
        let database = app.db
        let actor = try AuthContext.checkIsResearcher()
        do {
            return try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: job)
                let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
                let sink = try StudyExportArchiveSink(storage: storage, jobID: job, attemptID: lease.attemptID)
                var file = try FrozenExportFile(snapshot: receipt.header, outputCount: receipt.outputCount)
                switch renderer {
                case .completeRecord:
                    _ = try await CompleteRecordRenderer.render(
                        receipt, service: service, actor: actor, on: transaction
                    ) { outputs, record, revisions in
                        try file.append(clinical: record, outputs: outputs, header: receipt.header) { revisions[$0] ?? [] }
                    }
                case .paged:
                    _ = try await service.renderClinical(receipt, actor: actor, on: transaction, sql: sql, into: &file)
                }
                try await file.renderOmissions(jobID: job, on: sql)
                try await file.writeArchive(to: sink)
                let descriptor = try await sink.finish()
                try await file.insert(content: descriptor, on: transaction)
                // Roll back the lease, ready row and index while retaining the first sink's bytes.
                let members = try await index(job: job, on: sql)
                throw Rollback.rendered(Rendered(descriptor: descriptor, index: members))
            }
        } catch Rollback.rendered(let result) {
            return result
        }
    }

    static func index(job: UUID, on sql: any SQLDatabase) async throws -> [Data] {
        try await sql.raw("SELECT member FROM study_export_file_members WHERE job_id = \(bind: job) ORDER BY ordinal")
            .all()
            .map { try $0.decode(column: "member", as: Data.self) }
    }

    @Test
    func sealedClinicalCaptureRegeneratesArchiveAndIndex() async throws {
        let provider = InMemoryObjectStorageProvider()
        try await TestApp.withApp(storageProvider: provider, grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            try await TeamFixtures.assign(PublicationWorkflowFixtures.researcherPaths, to: TeamFixtures.researcherSubject)
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "independent-regeneration")
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let storage = app.grove[ObjectStorageService.self]
            let sql = try #require(app.db as? any SQLDatabase)

            try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                // Both renders replay this one seal, including its original capture ID, time and projection seed.
                let capture = try await service.createStudyExport(studyID: study, input: .init(
                    requestId: UUID().uuidString,
                    versions: .current,
                    scope: .init(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false)
                ))
                let job = try capture.id.requireId()
                try #require(capture.status == .queued && capture.outputCount == 2)
                let first = try await Self.renderAndRollBack(study: study, job: job, renderer: .completeRecord, app: app)
                try #require(try await sql.raw("SELECT id FROM study_export_files WHERE id = \(bind: job)").all().isEmpty)
                try #require(try await Self.index(job: job, on: sql).isEmpty)

                let ready = try await service.executeStudyExport(studyID: study, id: job)
                try #require(ready.status == .ready && ready.recordCount == 2)
                let row = try #require(try await sql.raw("SELECT content_descriptor FROM study_export_files WHERE id = \(bind: job)").first())
                let descriptor = try JSONDecoder().decode(
                    StudyExportArchiveStorage.Descriptor.self, from: row.decode(column: "content_descriptor", as: Data.self)
                )
                try #require(first.descriptor.scope != descriptor.scope)
                let firstBytes = try await Data(collecting: first.descriptor.download(from: storage), upTo: 64 * 1024)
                let secondBytes = try await Data(collecting: descriptor.download(from: storage), upTo: 64 * 1024)
                try #require(!firstBytes.isEmpty && first.index.count == 2)
                #expect(firstBytes == secondBytes)
                #expect(ready.sha256 == FHIRValidationClient.digest(secondBytes))
                #expect(first.index == (try await Self.index(job: job, on: sql)))
            }
        }
    }
}


extension FrozenArchiveRegenerationTests {
    /// Fluent runs a transaction body in its own task. Executing an export must still stop rendering when cancelled.
    @Test
    func renderTransactionObservesCancellation() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            try await TeamFixtures.assign(PublicationWorkflowFixtures.researcherPaths, to: TeamFixtures.researcherSubject)
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let (started, signal) = AsyncStream<Void>.makeStream()
            let render = Task {
                defer { signal.finish() }
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    let capture = try await service.createStudyExport(studyID: study, input: .init(
                        requestId: UUID().uuidString,
                        versions: .current,
                        scope: .init(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false)
                    ))
                    try await StudyService.$renderTransactionBegan.withValue({
                        signal.yield()
                        try await Task.sleep(for: .seconds(60))
                    }) {
                        _ = try await service.executeStudyExport(studyID: study, id: capture.id.requireId())
                    }
                }
            }
            var began = false
            for await _ in started {
                began = true
                break
            }
            try #require(began)
            let cancelled = ContinuousClock.now
            render.cancel()
            await #expect(throws: CancellationError.self) { try await render.value }
            #expect(ContinuousClock.now - cancelled < .seconds(30))
        }
    }
}
