// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct StudyExportGrantPagingTests {
    private struct Visit {
        let event: UUID
        var batches: [Int] = []
        var finished = false
    }

    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]
    private static let clinical = Components.Schemas.FrozenExportScope(
        tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false
    )

    @Test
    func captureRenderAndAuthorizeMoreThan8192ExactGrants() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let fixture = try await Self.prepare(app)
            let study = fixture.studyIDs[0]
            let bearer = try #require(token)
            let sql = try #require(app.db as? any SQLDatabase)
            let event = try Self.multiOutputEvent(source: fixture.source)
            let id = try await Self.accept(event, fixture: fixture, app: app)
            for revision in 2...129 {
                try await Self.attribute([(event, id)], fixture: fixture, revision: revision, app: app)
            }
            let expected = event.outputs.count * 129
            #expect(expected == 8_256)
            let request = UUID()
            let captured = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer, scope: Self.clinical)
            try #require(captured.status == .ok)
            let manifest = try FrozenStudyExportTests.manifest(captured)
            let job = try manifest.id.requireId()
            #expect(manifest.outputCount == 64)
            try await Self.checkSeal(job: job, sql: sql)
            try await Self.attribute([(event, id)], fixture: fixture, revision: 130, app: app)
            let replay = try await FrozenStudyExportTests.create(study: study, request: request, app: app, bearer: bearer, scope: Self.clinical)
            try #require(replay.status == .ok)
            #expect(try FrozenStudyExportTests.manifest(replay) == manifest)
            let grants = try await Self.checkSealedPages(study: study, job: job, expected: expected, app: app)

            await #expect(throws: StudyProjectionJSON.Failure.outputTooLarge) {
                try await Self.render(study: study, job: job, renderer: .completeRecord, app: app)
            }
            let rendered = try await Self.render(study: study, job: job, renderer: .paged, app: app)
            // Projecting the event streams its Provenance (8,256 grant references, over 1 MiB); no entry held in memory nears that size.
            let held = try await Self.heldEntries(study: study, job: job, app: app)
            #expect(held.largest < 128 * 1_024)
            #expect(held.streamed > 1_048_576)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job)"
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            try await Self.expectRendered(export, matches: rendered, job: job, app: app)
            try Self.checkArchive(export, grants: grants, revisions: Array(1...129))
            try await Self.checkLaterPageRevocation(study: study, job: job, fixture: fixture, app: app, bearer: bearer)
        }
    }

    @Test
    func pagedRendererMatchesCompleteRecordRendererAcrossEvents() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let fixture = try await Self.prepare(app)
            let study = fixture.studyIDs[0]
            let bearer = try #require(token)
            let sql = try #require(app.db as? any SQLDatabase)
            var events: [(event: ValidatedExchangeEvent, id: UUID)] = []
            for (sequence, record) in [(61, "paged-a"), (62, "paged-b"), (63, "paged-c")] {
                let event = try Self.multiOutputEvent(source: fixture.source, sequence: UInt64(sequence), recordID: record)
                events.append((event, try await Self.accept(event, fixture: fixture, app: app)))
            }
            // A later single-output event forms an inline run with the third event in the same sealed batch.
            _ = try await StudyDataFixture.accept(fixture, on: app, sequence: 64, recordID: "paged-d", studies: [0])
            // Two events cross the first page; the third fills it exactly and reads an empty second page at capture.
            for revision in 2...11 {
                try await Self.attribute(revision == 2 ? events : Array(events.prefix(2)), fixture: fixture, revision: revision, app: app)
            }
            try await Self.expectHistoryParity(study: study, app: app, bearer: bearer)
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer, scope: Self.clinical)
            try #require(created.status == .ok)
            let job = try FrozenStudyExportTests.manifest(created).id.requireId()
            #expect(try await Self.grantPageCount(job: job, sql: sql) == 10)
            let visits = Array(try await Self.grantVisits(study: study, job: job, app: app).dropFirst())
            let counts = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0.id == events[2].id ? [128] : [128, 128, 128, 128, 128, 64]) })
            #expect(visits.map(\.event) == events.reversed().map(\.id))
            #expect(Dictionary(uniqueKeysWithValues: visits.map { ($0.event, $0.batches) }) == counts)

            let reference = try await Self.render(study: study, job: job, renderer: .completeRecord, app: app)
            let paged = try await Self.render(study: study, job: job, renderer: .paged, app: app)
            #expect(reference.index == paged.index)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job)"
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            try await Self.expectRendered(export, matches: reference, job: job, app: app)
            try await Self.expectRendered(export, matches: paged, job: job, app: app)
            #expect(export.members.map(\.publicationRevisions) == [[1], Array(1...2), Array(1...11), Array(1...11)])
        }
    }
}


extension StudyExportGrantPagingTests {
    private static func checkSeal(job: UUID, sql: any SQLDatabase) async throws {
        #expect(try await Self.grantPageCount(job: job, sql: sql) == 64)
        await #expect(throws: (any Error).self) {
            try await sql.raw("""
                UPDATE study_export_capture_members SET member = member
                WHERE job_id = \(bind: job) AND kind = 'grant-page' AND ordinal = 64
                """)
                .run()
        }
    }

    private static func checkSealedPages(study: UUID, job: UUID, expected: Int, app: Application) async throws -> [UUID] {
        let service = app.grove[StudyService.self]
        return try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let store = StudyExportCaptureStore(sql: sql)
            let receipt = try await store.receipt(studyID: study, id: job)
            let actor = StudyExportOmissionCountTests.downloadResearcher
            var grants: [UUID] = []
            var provenance: StudyExportProvenance?
            var finished = false
            _ = try await service.authorizeExport(receipt, actor: actor, on: database, sql: sql) { event, _, page, last in
                let output = try #require(event.outputs.first)
                if provenance == nil {
                    var context = try StudyDataIdentifiers(studyID: study).context(
                        enrollmentID: output.enrollmentID, endsAt: event.enrollmentEnd, recordedAt: receipt.header.capturedAt
                    )
                    context.projectionIdentity = .init(captureSeed: receipt.header.projectionSeed, event: output.eventID)
                    provenance = try StudyExportProvenance(context: context)
                }
                let stream = try #require(provenance)
                try #require((1...128).contains(page.count))
                for grant in page {
                    try #require(grants.last.map { $0 < grant.id } ?? true)
                    try #require(grant.revision <= 129)
                    try stream.appendGrant(grant.id)
                    grants.append(grant.id)
                }
                if last {
                    // This check isolates the grant sequence with a single target.
                    try stream.appendTarget(output.fullURL)
                    try Self.checkStreamingDigest(stream.finish(policies: []))
                    finished = true
                }
            }
            #expect(finished)
            #expect(grants.count == expected)
            return grants
        }
    }

    private static func grantVisits(study: UUID, job: UUID, app: Application) async throws -> [Visit] {
        let service = app.grove[StudyService.self]
        return try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: job)
            var visits: [Visit] = []
            var previous: UUID?
            let actor = StudyExportOmissionCountTests.downloadResearcher
            _ = try await service.authorizeExport(receipt, actor: actor, on: database, sql: sql) { event, retained, grants, last in
                let id = try #require(event.outputs.first?.eventID)
                try #require(retained.outputs.count == event.outputs.count)
                if visits.last?.event != id {
                    try #require(visits.last?.finished ?? true)
                    visits.append(Visit(event: id))
                    previous = nil
                }
                try #require(visits[visits.count - 1].finished == false)
                for grant in grants {
                    try #require(previous.map { $0 < grant.id } ?? true)
                    previous = grant.id
                }
                visits[visits.count - 1].batches.append(grants.count)
                visits[visits.count - 1].finished = last
            }
            let unfinished = visits.filter { !$0.finished }
            try #require(unfinished.isEmpty)
            return visits
        }
    }

    private static func expectHistoryParity(study: UUID, app: Application, bearer: String) async throws {
        let created = try await FrozenStudyExportTests.create(
            study: study, request: UUID(), app: app, bearer: bearer, versions: .history, scope: Self.clinical
        )
        try #require(created.status == .ok)
        let job = try FrozenStudyExportTests.manifest(created).id.requireId()
        let reference = try await Self.render(study: study, job: job, renderer: .completeRecord, app: app)
        let path = "\(apiBasePath)/studies/\(study)/exports/\(job)"
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
        try await Self.expectRendered(export, matches: reference, job: job, app: app)
    }

    /// Projects every event as the paged renderer does and reports the largest entry or chunk held in memory
    /// and the bytes that arrived as streamed chunks.
    private static func heldEntries(study: UUID, job: UUID, app: Application) async throws -> (largest: Int, streamed: Int) {
        let service = app.grove[StudyService.self]
        return try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: job)
            var pending: StudyExportClinicalRecord?
            var largest = 0
            var streamed = 0
            let actor = StudyExportOmissionCountTests.downloadResearcher
            _ = try await service.authorizeExport(receipt, actor: actor, on: database, sql: sql) { event, retained, grants, last in
                var record = try pending ?? StudyExportClinicalRecord(event, header: receipt.header)
                try record.append(grants)
                pending = last ? nil : record
                guard last else {
                    return
                }
                let projected = try record.project(retained, versions: .current)
                try projected.projection.write(to: { _ in }) { _, bytes in
                    largest = max(largest, bytes.count)
                } chunk: { bytes in
                    largest = max(largest, bytes.count)
                    streamed += bytes.count
                }
            }
            return (largest, streamed)
        }
    }

    private static func grantPageCount(job: UUID, sql: any SQLDatabase) async throws -> Int {
        let root = try #require(try await sql.raw("SELECT grant_page_count FROM study_export_jobs WHERE id = \(bind: job)").first())
        return try root.decode(column: "grant_page_count", as: Int.self)
    }

    private static func render(
        study: UUID, job: UUID, renderer: FrozenArchiveRegenerationTests.Renderer, app: Application
    ) async throws -> FrozenArchiveRegenerationTests.Rendered {
        try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
            try await FrozenArchiveRegenerationTests.renderAndRollBack(study: study, job: job, renderer: renderer, app: app)
        }
    }

    private static func expectRendered(
        _ export: FrozenTaskExportTests.Export, matches rendered: FrozenArchiveRegenerationTests.Rendered, job: UUID, app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let storage = app.grove[ObjectStorageService.self]
        let bytes = try await Data(collecting: rendered.descriptor.download(from: storage), upTo: 256 * 1_024 * 1_024)
        #expect(bytes == export.data)
        #expect(export.manifest.sha256 == FHIRValidationClient.digest(bytes))
        #expect(rendered.index == (try await FrozenArchiveRegenerationTests.index(job: job, on: sql)))
    }

    private static func checkArchive(_ export: FrozenTaskExportTests.Export, grants: [UUID], revisions: [Int]) throws {
        let records = export.members.filter { $0.kind == .record }
        try #require(records.count == 1)
        #expect(records.first?.publicationRevisions == revisions)
        let entries = try TarArchiveFixture.extract(export.data).entries
        var resources: [[String: Any]] = []
        for part in entries where part.path.hasPrefix("data/") && part.path.hasSuffix(".ndjson") {
            for line in part.bytes.split(separator: 0x0A) {
                resources.append(try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]))
            }
        }
        func typed(_ type: String) -> [[String: Any]] {
            resources.filter { $0["resourceType"] as? String == type }
        }
        let derivations = typed("Provenance").compactMap { $0["entity"] as? [[String: Any]] }.filter { $0.count == grants.count }
        try #require(derivations.count == 1)
        let entities = try #require(derivations.first).map { entity in
            ((entity["what"] as? [String: Any])?["identifier"] as? [String: Any])?["value"] as? String
        }
        #expect(entities == grants.map { $0.uuidString.lowercased() })
        #expect(typed("PlanDefinition").count == revisions.count)
        let observations = typed("Observation")
        #expect(observations.count == 64)
        for observation in observations {
            let studies = (observation["extension"] as? [[String: Any]] ?? []).filter {
                $0["url"] as? String == "http://hl7.org/fhir/StructureDefinition/workflow-researchStudy"
            }
            #expect(studies.count == revisions.count)
        }
        let membership = try #require(entries.first { $0.path == "clinical-membership.ndjson" })
        let rows = try membership.bytes.split(separator: 0x0A).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        }
        #expect(rows.count == 64)
        #expect(rows.allSatisfy { $0["publicationRevisions"] as? [Int] == revisions })
    }

    /// The enrollment stays active. Only grants that a later sealed page names lose their live consent.
    private static func checkLaterPageRevocation(
        study: UUID, job: UUID, fixture: ClinicalEventStoreTests.Fixture, app: Application, bearer: String
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let path = "\(apiBasePath)/studies/\(study)/exports/\(job)"
        let before = try await app.sendRequest(.GET, path) { $0.bearerAuth(bearer) }
        #expect(before.status == .ok)
        let row = try #require(try await sql.raw("""
            SELECT member FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'event' AND ordinal = 1
            """)
            .first())
        let sealed = try JSONDecoder().decode(StudyExportCaptureStore.Event.self, from: row.decode(column: "member", as: Data.self))
        let firstPage = Set(sealed.grants.map(\.revision))
        let revision = try #require((2...129).first { !firstPage.contains($0) })
        try await Self.revokeGrants(revision: revision, enrollment: fixture.enrollmentIDs[0], on: app.db)
        let refused = try await app.sendRequest(.GET, path) { $0.bearerAuth(bearer) }
        #expect(refused.status == .forbidden)

        let service = app.grove[StudyService.self]
        let pages = try await app.db.transaction { database in
            var pages = 0
            let sql = try #require(database as? any SQLDatabase)
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: job)
            let actor = StudyExportOmissionCountTests.downloadResearcher
            do {
                _ = try await service.authorizeExport(receipt, actor: actor, on: database, sql: sql) { _, _, grants, _ in
                    try #require(grants.allSatisfy { $0.revision != revision })
                    pages += 1
                }
                Issue.record("A revoked later page must refuse the export")
            } catch let error as ServerError {
                #expect(error.status == .forbidden)
            }
            return pages
        }
        // The first sealed page still matched live grants before the later page refused.
        #expect(pages >= 1)
    }

    /// No product route revokes a single consent. Remove its grants from the disposable test database instead.
    private static func revokeGrants(revision: Int, enrollment: UUID, on database: any Database) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            let delete: SQLQueryString = "DELETE FROM study_data_grants WHERE enrollment_id = \(bind: enrollment) AND revision = \(bind: revision)"
            if transaction is any PostgresDatabase {
                try await sql.raw("ALTER TABLE public.study_data_grants DISABLE TRIGGER study_data_grants_no_mutation").run()
                try await sql.raw(delete).run()
                try await sql.raw("ALTER TABLE public.study_data_grants ENABLE TRIGGER study_data_grants_no_mutation").run()
            } else {
                try #require(transaction is any SQLiteDatabase)
                let trigger = "study_data_grants_no_delete"
                let row = try #require(try await sql.raw("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = \(bind: trigger)").first())
                let definition = try row.decode(column: "sql", as: String.self)
                try await sql.raw("DROP TRIGGER \(ident: trigger)").run()
                try await sql.raw(delete).run()
                try await sql.raw("\(unsafeRaw: definition)").run()
            }
        }
    }

    private static func checkStreamingDigest(_ stream: StudyExportProvenance.Entry) throws {
        var digest = SHA256()
        var byteCount = 0
        try stream.write { chunk in
            digest.update(data: chunk)
            byteCount += chunk.count
        }
        try #require(byteCount > 1_048_576)
        var replay = SHA256()
        try stream.write { replay.update(data: $0) }
        #expect(replay.finalize() == digest.finalize())
    }

    private static func prepare(_ app: Application) async throws -> ClinicalEventStoreTests.Fixture {
        try await ClinicalEventStoreTests.prepare(
            on: app,
            measurementWindow: .init(calendar: .gregorian, timeZone: "UTC", start: .oldestSample(.init(_type: .oldestSample)))
        )
    }

    private static func accept(_ event: ValidatedExchangeEvent, fixture: ClinicalEventStoreTests.Fixture, app: Application) async throws -> UUID {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await ClinicalEventStore(database: app.db).accept(
                event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
            )
            .eventID
        }
    }

    private static func attribute(
        _ events: [(event: ValidatedExchangeEvent, id: UUID)], fixture: ClinicalEventStoreTests.Fixture, revision: Int, app: Application
    ) async throws {
        try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: fixture.studyIDs[0])
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let consent = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: fixture.enrollmentIDs[0], on: app, revision: revision)
            for (event, id) in events {
                let receipt = try await ClinicalAttributionStore(database: app.db).attribute(
                    eventID: id,
                    sourceID: fixture.source.id,
                    commandID: UUID(),
                    targets: [.init(consentID: try consent.requireID(), outputFullURLs: event.outputs.map(\.fullURL))],
                    installation: fixture.installation
                )
                try #require(receipt.authorizedOutputCount == event.outputs.count)
            }
        }
    }

    private static func multiOutputEvent(source: SourceBinding, sequence: UInt64 = 50, recordID: String? = nil) throws -> ValidatedExchangeEvent {
        let raw = try LocalPointEventFixture.bytes(
            source: source, sequence: sequence, recordID: recordID, fixtureURL: NativeIdentifierFixture.healthKitURL()
        )
        var document = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        var entries = try #require(document["entry"] as? [[String: Any]])
        let observation = try #require(entries.first { ($0["resource"] as? [String: Any])?["resourceType"] as? String == "Observation" })
        let index = try #require(entries.firstIndex { ($0["resource"] as? [String: Any])?["resourceType"] as? String == "Provenance" })
        var provenance = try #require(entries[index]["resource"] as? [String: Any])
        var targets = try #require(provenance["target"] as? [[String: Any]])
        for ordinal in 1..<64 {
            var copy = observation
            let discriminator = "grant-page-\(recordID ?? "default")-\(ordinal)"
            let address = try StudyProjectionFixture.replaceKey(in: &copy, role: .sourceOutput, discriminator: discriminator)
            targets.append(["reference": address])
            entries.append(copy)
        }
        provenance["target"] = targets
        entries[index]["resource"] = provenance
        document["entry"] = entries
        let system = try Components.Schemas.ParticipantSource(source).nativeRecordIdentifierSystem()
        let native = recordID == nil ? NativeIdentifierFixture.uuid : String(format: "00000000-0000-4000-8000-%012llx", sequence)
        let bytes = try NativeIdentifierFixture.adding(
            [["system": system.rawValue, "value": native]], to: JSONSerialization.data(withJSONObject: document)
        )
        return try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "fixture")
    }
}
