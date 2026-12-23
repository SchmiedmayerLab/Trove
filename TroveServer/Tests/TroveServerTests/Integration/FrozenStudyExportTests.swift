// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct FrozenStudyExportTests {
    static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    static func create(
        study: UUID,
        request: UUID,
        app: Application,
        bearer: String?,
        versions: Components.Schemas.StudyDataVersions = .current,
        scope: Components.Schemas.FrozenExportScope? = nil
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/exports", beforeRequest: { http in
            http.bearerAuth(bearer)
            http.headers.contentType = .json
            let input = Components.Schemas.FrozenExportRequest(requestId: request.uuidString, versions: versions, scope: scope)
            http.body = .init(data: try JSONEncoder().encode(input))
        })
    }

    static func manifest(_ response: TestingHTTPResponse) throws -> Components.Schemas.FrozenExport {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { source in
            try TroveDateTranscoder().decode(source.singleValueContainer().decode(String.self))
        }
        return try decoder.decode(Components.Schemas.FrozenExport.self, from: Data(response.body.readableBytesView))
    }

    private static func checkRevocation(
        _ original: ValidatedExchangeEvent, fixture: ClinicalEventStoreTests.Fixture, app: Application, bearer: String?, path: String
    ) async throws {
        let study = fixture.studyIDs[0]
        let captured = try await create(study: study, request: UUID(), app: app, bearer: bearer)
        let pending = try Self.manifest(captured)
        try await StudyDataFixture.retract(original, fixture: fixture, on: app)
        let execution = "\(apiBasePath)/studies/\(study)/exports/\(pending.id)/execution?background=false"
        try await app.test(.POST, execution, beforeRequest: { $0.bearerAuth(bearer) }) { #expect($0.status == .forbidden) }
        for suffix in ["", "/records", "/download"] {
            try await app.test(.GET, path + suffix, beforeRequest: { $0.bearerAuth(bearer) }) { #expect($0.status == .forbidden) }
        }
    }

    private static func rejectDisclosure(using sql: any SQLDatabase, postgres: Bool) async throws {
        if postgres {
            try await sql.raw("""
                CREATE TRIGGER reject_export_read BEFORE INSERT ON audit_events FOR EACH ROW
                WHEN (NEW.action = 'study.export.disclosure') EXECUTE FUNCTION trove_reject_audit_mutation()
                """)
                .run()
        } else {
            try await sql.raw("""
                CREATE TRIGGER reject_export_read BEFORE INSERT ON audit_events WHEN NEW.action = 'study.export.disclosure'
                BEGIN SELECT RAISE(ABORT, 'Synthetic audit failure'); END
                """)
                .run()
        }
    }

    private static func restoreDisclosure(using sql: any SQLDatabase, postgres: Bool) async throws {
        if postgres {
            try await sql.raw("DROP TRIGGER reject_export_read ON audit_events").run()
        } else {
            try await sql.raw("DROP TRIGGER reject_export_read").run()
        }
    }

    @Test
    func frozenMembershipSurvivesNewEventsAndRetractionDeniesAllReads() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let original = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let request = UUID()
            let created = try await Self.create(study: study, request: request, app: app, bearer: bearer)
            try #require(created.status == .ok)
            let job = try Self.manifest(created)
            #expect(job.status == .queued)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job.id)"
            _ = try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "new-record")
            let executed = try await app.sendRequest(.POST, path + "/execution?background=false", beforeRequest: { $0.bearerAuth(bearer) })
            try #require(executed.status == .ok)
            let ready = try Self.manifest(executed)
            #expect(ready.status == .ready && ready.recordCount == 1 && ready.outputCount == job.outputCount)
            let first = try await app.sendRequest(.GET, path + "/download", beforeRequest: { $0.bearerAuth(bearer) })
            try #require(first.status == .ok)
            let bytes = Data(first.body.readableBytesView)
            try Self.checkArchive(bytes, manifest: ready)
            let retry = try await Self.create(study: study, request: request, app: app, bearer: bearer)
            #expect(try Self.manifest(retry) == ready)
            let second = try await app.sendRequest(.GET, path + "/download", beforeRequest: { $0.bearerAuth(bearer) })
            #expect(Data(second.body.readableBytesView) == bytes)
            let page = try await app.sendRequest(.GET, path + "/records?limit=1", beforeRequest: { $0.bearerAuth(bearer) })
            let index = try page.content.decode(Components.Schemas.FrozenExportPage.self)
            #expect(index.members.count == 1 && index.nextOffset == nil)
            #expect(index.members.first?.subjectSystem == "urn:trove:study:" + study.uuidString.lowercased() + ":participants")
            try await Self.checkRevocation(original, fixture: fixture, app: app, bearer: bearer, path: path)
        }
    }

    @Test
    func frozenArchiveStreamsPastTheLivePageByteBudget() async throws {
        let capacity = try CollectionCapacityConfiguration(environment: [
            "STUDY_EXPORT_MAX_BUNDLE_BYTES": "65536",
            "STUDY_EXPORT_MAX_PAGE_BYTES": "98304"
        ])
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live, collectionCapacity: capacity) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            for index in 1...4 {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(index), recordID: "part-\(index)", noteBytes: 32 * 1024)
            }
            let study = fixture.studyIDs[0]
            let dataPath = "\(apiBasePath)/studies/\(study)/data?limit=4"
            try await app.test(.GET, dataPath, beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .serviceUnavailable)
                #expect($0.body.string.contains("response limit"))
            }
            let captured = try await Self.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(captured.status == .ok)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(try Self.manifest(captured).id)"
            let result = try await FrozenTaskExportTests.execute(path, app: app, bearer: try #require(bearer))
            #expect(result.members.count == 4 && result.manifest.outputCount == 4)
            #expect(result.data.count > capacity.export.pageBytes)
            try Self.checkArchive(result.data, manifest: result.manifest)
            try await Self.checkRecordPages(path, members: result.members, app: app, bearer: bearer)
        }
    }

    @Test
    func archiveHistoryListsCurrentAndSupersededResources() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app, sequence: 1)
            try await StudyDataFixture.accept(fixture, on: app, sequence: 2)
            let scope = Components.Schemas.FrozenExportScope(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false)
            let study = fixture.studyIDs[0]
            let created = try await Self.create(study: study, request: UUID(), app: app, bearer: bearer, versions: .history, scope: scope)
            try #require(created.status == .ok)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(try Self.manifest(created).id)"
            try await StudyDataFixture.accept(fixture, on: app, sequence: 3)
            let executed = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
            try #require(executed.status == .ok)
            let downloaded = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            try #require(downloaded.status == .ok)
            let bytes = Data(downloaded.body.readableBytesView)
            try Self.checkArchive(bytes, manifest: Self.manifest(executed))
            let entries = try TarArchiveFixture.extract(bytes).entries
            let membership = try #require(entries.first { $0.path == "clinical-membership.ndjson" })
            let rows = try membership.bytes.split(separator: 0x0A).map {
                try JSONDecoder().decode(ClinicalMembership.self, from: Data($0))
            }
            #expect(rows.count == 2 && rows.filter(\.isCurrent).count == 1)
            #expect(Set(rows.map(\.version)).count == 2)
            #expect(rows.allSatisfy { !$0.sourceProfiles.isEmpty && !$0.publicationRevisions.isEmpty })
            let ids = try entries.filter { $0.path.hasPrefix("data/Observation/") }.flatMap { part in
                try part.bytes.split(separator: 0x0A).map { line in
                    try #require(try StudyProjectionJSON.readResult(Data(line))["id"]?.string)
                }
            }
            #expect(Set(rows.map(\.resource)) == Set(ids.map { "Observation/" + $0 }))
            try await Self.checkClinicalIndex(rows, path: path, app: app, bearer: bearer)
        }
    }

    @Test
    func streamedDownloadOpensStorageOnlyAfterDisclosureCommits() async throws {
        let storage = RecordingDownloadStorage()
        try await TestApp.withApp(token: .researcher(groups: Self.groups), storageProvider: storage, grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let response = try await Self.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(response.status == .ok)
            let job = try Self.manifest(response)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job.id)"
            let executed = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
            try #require(executed.status == .ok)
            let ready = try Self.manifest(executed)
            let sql = try #require(app.db as? any SQLDatabase)
            let postgres = app.db is any PostgresDatabase
            await storage.reset()
            try await Self.rejectDisclosure(using: sql, postgres: postgres)
            let denied = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            #expect(denied.status.code >= 500)
            #expect(await storage.reads == 0)

            try await Self.restoreDisclosure(using: sql, postgres: postgres)
            let disclosed = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            try #require(disclosed.status == .ok)
            #expect(await storage.reads > 0)
            let bytes = Data(disclosed.body.readableBytesView)
            #expect(bytes.count == ready.byteCount)
            #expect(FHIRValidationClient.digest(bytes) == ready.sha256)
        }
    }

    @Test
    func mandatoryDisclosureAuditRollsBackExecution() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let created = try await Self.create(study: study, request: UUID(), app: app, bearer: bearer)
            let job = try Self.manifest(created)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.rejectDisclosure(using: sql, postgres: app.db is any PostgresDatabase)
            let response = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/exports/\(job.id)/execution?background=false", beforeRequest: {
                $0.bearerAuth(bearer)
            })
            #expect(response.status.code >= 500)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
            #expect(try await sql.raw("SELECT ordinal FROM study_export_file_members").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_index_builds").all().isEmpty)
            let execution = try #require(try await sql.raw("SELECT attempt_id FROM study_export_executions").first())
            #expect(try execution.decode(column: "attempt_id", as: UUID?.self) == nil)
            try await Self.restoreDisclosure(using: sql, postgres: app.db is any PostgresDatabase)
            let retried = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/exports/\(job.id)/execution?background=false", beforeRequest: {
                $0.bearerAuth(bearer)
            })
            try #require(retried.status == .ok)
            let ready = try Self.manifest(retried)
            #expect(ready.status == .ready && ready.recordCount == 1)
            #expect(try await sql.raw("SELECT ordinal FROM study_export_file_members").all().count == 1)
            #expect(try await sql.raw("SELECT job_id FROM study_export_index_builds").all().count == 1)
        }
    }

    @Test(arguments: [
        ["/Test Group/admin", "/Test Group/data-reader"],
        ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/audit-reader"],
        ["/Test Group/researcher", "/Test Group/data-reader", "/Other Group/principal-investigator"],
        ["/Test Group/researcher", "/Other Group/data-exporter"]
    ])
    func exportGrantsAreStudyScoped(groups: [String]) async throws {
        try await TestApp.withApp(token: .researcher(groups: groups)) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let response = try await Self.create(study: fixture.studyIDs[0], request: UUID(), app: app, bearer: bearer)
            #expect(response.status == .forbidden)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs").all().isEmpty)
        }
    }
}


extension FrozenStudyExportTests {
    private struct ClinicalMembership: Decodable {
        let resource: String
        let version: String
        let isCurrent: Bool
        let sourceProfiles: [String]
        let publicationRevisions: [Int]
    }

    struct Line {
        let bytes: Data
        let resources: [StudyProjectionJSON]
    }

    private struct ArchiveManifest: Decodable {
        struct File: Decodable {
            let path: String
            let sha256: String
            let byteCount: UInt64
        }

        struct Capture: Decodable {
            let studyId: String
            let id: String
            let scope: Components.Schemas.FrozenExportScope?
        }

        let formatVersion: Int
        let capture: Capture
        let files: [File]
    }

    private static func checkClinicalIndex(_ rows: [ClinicalMembership], path: String, app: Application, bearer: String?) async throws {
        let index = try await app.sendRequest(.GET, path + "/records") { $0.bearerAuth(bearer) }
        try #require(index.status == .ok)
        let page = try index.content.decode(Components.Schemas.FrozenExportPage.self)
        for record in page.members {
            for (output, version) in zip(record.outputs, record.versions) {
                let address = "Observation/" + output.fullUrl.dropFirst("urn:uuid:".count)
                let match = try #require(rows.first { $0.resource == address })
                #expect(match.version == version && match.isCurrent == output.isCurrent && match.sourceProfiles == output.sourceProfiles)
            }
        }
    }

    private static func checkRecordPages(
        _ path: String, members: [Components.Schemas.FrozenExportMember], app: Application, bearer: String?
    ) async throws {
        for offset in [0, 2, 4] {
            let response = try await app.sendRequest(.GET, path + "/records?offset=\(offset)&limit=2") {
                $0.bearerAuth(bearer)
            }
            try #require(response.status == .ok)
            let page = try response.content.decode(Components.Schemas.FrozenExportPage.self)
            let end = min(offset + 2, members.count)
            #expect(page.members == Array(members[offset..<end]))
            #expect(page.nextOffset == (end < members.count ? end : nil))
        }
        let invalid = try await app.sendRequest(.GET, path + "/records?offset=5") { $0.bearerAuth(bearer) }
        #expect(invalid.status == .badRequest)
    }

    static func checkArchive(_ data: Data, manifest: Components.Schemas.FrozenExport) throws {
        let archive = try TarArchiveFixture.extract(data)
        let entry = try #require(archive.entries.last)
        #expect(entry.path == "manifest.json")
        let indexed = try JSONDecoder().decode(ArchiveManifest.self, from: entry.bytes)
        #expect(indexed.formatVersion == 1 && indexed.capture.id == manifest.id && indexed.capture.studyId == manifest.studyId)
        #expect(indexed.capture.scope == manifest.scope)
        #expect(archive.sha256 == manifest.sha256 && data.count == manifest.byteCount)
        #expect(archive.entries.dropLast().map(\.path) == indexed.files.map(\.path))
        #expect(archive.entries.dropLast().map(\.sha256) == indexed.files.map(\.sha256))
        #expect(archive.entries.dropLast().map(\.byteCount) == indexed.files.map(\.byteCount))
        #expect(archive.entries.contains { $0.path == "codebook.json" })
        #expect(archive.entries.contains { $0.path.hasPrefix("data/Observation/") })
    }

    static func checkPublishedQuestionnaire(
        in data: Data, assignment: TaskOccurrenceStore.Item, task: StudyProjectionJSON
    ) throws {
        let entries = try TarArchiveFixture.extract(data).entries
        let instrument = try #require(entries.first {
            $0.path.hasSuffix("/questionnaire-\(assignment.revision)-\(assignment.componentId.lowercased()).json")
        })
        #expect(instrument.sha256 == assignment.sha256)
        let questionnaire = try StudyProjectionJSON.readResult(instrument.bytes)
        let url = try #require(questionnaire["url"]?.string)
        let version = try #require(questionnaire["version"]?.string)
        #expect(task["input"]?.array?.contains { $0["valueCanonical"]?.string == url + "|" + version } == true)
    }

    static func lines(_ data: Data) throws -> [Line] {
        let archive = try TarArchiveFixture.extract(data)
        let records = try archive.entries.filter { $0.path.hasPrefix("data/") && $0.path.hasSuffix(".ndjson") }.flatMap { entry in
            try entry.bytes.split(separator: 0x0A).map { try StudyProjectionJSON.readResult(Data($0)) }
        }
        let responses = records.filter { $0["resourceType"]?.string == "QuestionnaireResponse" }
        return try records.filter { $0["resourceType"]?.string == "Task" }.map { task in
            var related = [task]
            if let reference = task["output"]?.array?.first?["valueReference"]?["reference"]?.string {
                let id = try #require(reference.split(separator: "/").dropFirst().first)
                related.append(try #require(responses.first { $0["id"]?.string == String(id) }))
            }
            let bytes = try related.reduce(into: Data()) { bytes, resource in
                bytes.append(try resource.encoded())
                bytes.append(0x0A)
            }
            return Line(bytes: bytes, resources: related)
        }
    }

    static func task(_ lines: [Line], id: String) throws -> Line {
        try #require(lines.first { $0.resources.first?["id"]?.string == id && $0.resources.first?["resourceType"]?.string == "Task" })
    }

    /// Writes exported bytes for external validation when a directory is supplied.
    static func retain(_ data: Data, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["TROVE_EXPORT_EVIDENCE_DIRECTORY"] else {
            return
        }
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".tar"))
    }
    @Test
    func mandatoryDisclosureAuditRollsBackCaptureAndEnqueue() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await StudyDataFixture.accept(fixture, on: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let postgres = app.db is any PostgresDatabase
            let study = fixture.studyIDs[0]
            let request = UUID()
            try await Self.rejectDisclosure(using: sql, postgres: postgres)
            let failed = try await Self.create(study: study, request: request, app: app, bearer: bearer)
            #expect(failed.status.code >= 500)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM study_export_executions").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_members").all().isEmpty)

            try await Self.restoreDisclosure(using: sql, postgres: postgres)
            let retried = try await Self.create(study: study, request: request, app: app, bearer: bearer)
            try #require(retried.status == .ok)
            let id = try Self.manifest(retried).id
            let captures = try await sql.raw("SELECT id, event_count, task_count FROM study_export_jobs").all()
            let executions = try await sql.raw("SELECT id FROM study_export_executions").all()
            #expect(try captures.map { try $0.decode(column: "id", as: UUID.self) } == [UUID(uuidString: id)])
            let capture = try #require(captures.first)
            #expect(try capture.decode(column: "event_count", as: Int64.self) == 1)
            #expect(try capture.decode(column: "task_count", as: Int64.self) == 0)
            let members = try await sql.raw("SELECT job_id, kind, ordinal FROM study_export_capture_members").all()
            let event = try #require(members.first)
            #expect(members.count == 1)
            #expect(try event.decode(column: "job_id", as: UUID.self) == UUID(uuidString: id))
            #expect(try event.decode(column: "kind", as: String.self) == "event")
            #expect(try event.decode(column: "ordinal", as: Int64.self) == 1)
            #expect(try executions.map { try $0.decode(column: "id", as: UUID.self) } == [UUID(uuidString: id)])
        }
    }
}


extension FrozenStudyExportTests {
    private static func seedIndexCapacityFixture(
        _ queued: Components.Schemas.FrozenExport, on app: Application
    ) async throws -> Data {
        let job = try queued.id.requireId()
        let sql = try #require(app.db as? any SQLDatabase)
        let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
        let sink = try StudyExportArchiveSink(storage: app.grove[ObjectStorageService.self], jobID: job, attemptID: lease.attemptID)
        let archive = Data(count: 1024) // An empty tar archive.
        try await sink.write(archive)
        let content = try await sink.finish()
        var ready = queued
        ready.status = .ready
        ready.recordCount = 3
        ready.byteCount = archive.count
        ready.sha256 = content.contentSHA256
        let manifest = try JSONEncoder().encode(ready)
        let descriptor = try JSONEncoder().encode(content)
        let index = try StudyExportRecordIndex()
        for (line, count) in [250, 250, 600].enumerated() {
            try index.append(.init(member: .init(
                line: line + 1,
                kind: .record,
                bundleId: "synthetic",
                subjectId: String(repeating: "/é", count: count),
                versions: [],
                outputs: [],
                sha256: "synthetic",
                byteCount: 0,
                publicationRevisions: []
            )))
        }
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            try await index.insert(count: 3, under: lease, on: sql)
            try await sql.raw("""
                INSERT INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
                VALUES (\(bind: job), \(bind: lease.attemptID), \(bind: manifest), 3, \(bind: descriptor))
                """)
                .run()
        }
        return archive
    }

    @Test
    func readyIndexUsesConfiguredBudgetAndArchiveRemainsAvailable() async throws {
        let capacity = try CollectionCapacityConfiguration(environment: [
            "STUDY_EXPORT_MAX_BUNDLE_BYTES": "1",
            "STUDY_EXPORT_MAX_PAGE_BYTES": "1028"
        ])
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live, collectionCapacity: capacity) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let created = try await Self.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let job = try Self.manifest(created)
            let archive = try await Self.seedIndexCapacityFixture(job, on: app)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job.id)"
            for offset in 0..<2 {
                let page = try await app.sendRequest(.GET, path + "/records?offset=\(offset)&limit=3") { $0.bearerAuth(bearer) }
                try #require(page.status == .ok)
                #expect(page.body.readableBytes <= capacity.export.pageBytes)
                let index = try page.content.decode(Components.Schemas.FrozenExportPage.self)
                #expect(index.members.map(\.line) == [offset + 1])
                #expect(index.nextOffset == offset + 1)
            }
            try await app.test(.GET, path + "/records?offset=2", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .serviceUnavailable)
                #expect($0.body.string.contains("Download the export archive"))
            }
            try await app.test(.GET, path + "/download", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .ok)
                #expect(Data($0.body.readableBytesView) == archive)
            }
        }
    }
}


extension FrozenStudyExportTests {
    static let live = GrantorAuthorityProvider { actor in
        .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [])
    }
}
