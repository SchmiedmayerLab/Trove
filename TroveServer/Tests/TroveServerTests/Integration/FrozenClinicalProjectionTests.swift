// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIClient
@testable import TroveServer
import VaporTesting


struct FrozenClinicalProjectionTests {
    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    @Test
    func sealedCaptureRegeneratesIdenticalClinicalBytesAboveLiveBundleBudget() async throws {
        let capacity = try CollectionCapacityConfiguration(environment: ["STUDY_EXPORT_MAX_BUNDLE_BYTES": "1024"])
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live, collectionCapacity: capacity
        ) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let capture = try await Self.capture(study, app: app, bearer: #require(token))
            let export = capture.export
            let id = try export.manifest.id.requireId()
            let rebuilt = try await Self.reproject(study: study, id: id, on: app)
            let members = export.members.filter { $0.kind == .record }
            let member = try #require(members.first)
            #expect(members.count == 1)
            #expect(member.sha256 == FHIRValidationClient.digest(rebuilt))
            #expect(member.byteCount == rebuilt.count)

            #expect(rebuilt.count > capacity.export.bundleBytes)
            let replay = try await FrozenTaskExportTests.execute(export.path, app: app, bearer: #require(token))
            #expect(replay.manifest == export.manifest)
            #expect(replay.data == export.data)

            let resources = try await ArchiveBundleFixture.resources(in: rebuilt)
            try #require(!resources.isEmpty)
            let grouped = Dictionary(grouping: resources, by: { $0.type.rawValue })
            let expected = grouped.keys.sorted().map { type in
                grouped[type, default: []].reduce(into: Data()) { bytes, resource in
                    bytes.append(resource.bytes)
                    bytes.append(0x0A)
                }
            }
            let parts = try Self.clinicalParts(in: export.data)
            #expect(parts.map(\.bytes) == expected)
        }
    }

    @Test
    func accountCharacteristicsStayOutOfClinicalExchange() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let bearer = try #require(token)
            let baseline = try await Self.capture(study, app: app, bearer: bearer)
            let observations = [
                AccountAttributeTests.read(.biologicalSex, "2"),
                AccountAttributeTests.read(.bloodType, "3"),
                AccountAttributeTests.read(.fitzpatrickSkinType, "4"),
                AccountAttributeTests.read(.wheelchairUse, "2"),
                AccountAttributeTests.read(.dateOfBirth, "2000-02-29")
            ]
            try await Self.observe(observations, fixture: fixture, on: app)

            let client = try RecordingTransferHTTPTests.client(app, token: bearer)
            let page = try await client.getStudyData(.init(path: .init(studyId: study.uuidString))).ok.body.json
            try #require(page.records.count == 1)
            let resources = try StudyDataFixture.resources(#require(page.records.first))
            #expect(resources.filter { $0["resourceType"] as? String == "Observation" }.count == 1)

            let current = try await Self.capture(study, app: app, bearer: bearer)
            try Self.expectSameClinicalExchange(current.export, as: baseline.export, without: observations)
        }
    }

    @Test
    func separateCapturesUseDisjointClinicalIDsAndKeepSeedsPrivate() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let bearer = try #require(token)
            let first = try await Self.capture(study, app: app, bearer: bearer)
            let second = try await Self.capture(study, app: app, bearer: bearer)
            let firstMember = try #require(first.export.members.first { $0.kind == .record })
            let secondMember = try #require(second.export.members.first { $0.kind == .record })
            try #require(!firstMember.versions.isEmpty)
            #expect(firstMember.versions == secondMember.versions)
            #expect(firstMember.bundleId != secondMember.bundleId)
            let firstResources = try Self.clinicalResources(in: first.export.data)
            let secondResources = try Self.clinicalResources(in: second.export.data)
            let firstIDs = Set(try firstResources.map { try #require($0["id"]?.string) })
            let secondIDs = Set(try secondResources.map { try #require($0["id"]?.string) })
            try #require(!firstIDs.isEmpty && !secondIDs.isEmpty)
            #expect(firstResources.map { $0["resourceType"]?.string } == secondResources.map { $0["resourceType"]?.string })
            #expect(firstIDs.count == firstResources.count && secondIDs.count == secondResources.count)
            #expect(firstIDs.isDisjoint(with: secondIDs))

            let sql = try #require(app.db as? any SQLDatabase)
            let store = StudyExportCaptureStore(sql: sql)
            for capture in [first, second] {
                let receipt = try await store.receipt(studyID: study, id: capture.export.manifest.id.requireId())
                let seed = receipt.header.projectionSeed.uuidString.lowercased()
                let encoder = JSONEncoder()
                let ready = try encoder.encode(capture.export.manifest)
                let index = try encoder.encode(capture.export.members)
                let disclosed = [capture.created, ready, index, capture.export.data].contains { bytes in
                    String(decoding: bytes, as: UTF8.self).lowercased().contains(seed)
                }
                #expect(!disclosed)
            }
        }
    }

    @Test
    func liveAndArchivedRecordingLinksUseTheEarliestGrant() async throws {
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"),
            validator: ClinicalEventBatchTests.validator(),
            grantorAuthority: FrozenStudyExportTests.live
        ) { app, token in
            let fixture = try await StudyRecordingFixture.prepare(on: app, token: token)
            let study = fixture.source.studyIDs[0]
            try await Self.attributeRecordingUnderNextRevision(fixture, study: study, on: app)
            let reader = try await StudyRecordingFixture.readerToken(groups: Self.groups)
            let client = try RecordingTransferHTTPTests.client(app, token: reader)
            let page = try await client.getStudyData(.init(path: .init(studyId: study.uuidString))).ok.body.json
            let live = try #require(page.records.first)
            let bundle = try StudyProjectionJSON.readResult(#require(Data(base64Encoded: live.bundleBase64)))
            let liveResources = try #require(bundle["entry"]?.array).compactMap { $0["resource"] }

            let export = try await Self.captureMatchingCompleteRecordRenderer(study, app: app, bearer: reader)
            let archivedResources = try Self.clinicalResources(in: export.data)
            let members = export.members.filter { $0.kind == .record }
            try #require(members.map(\.publicationRevisions) == [[1, 2]])
            let expected = StudyRecordingLocation.path(studyID: study, grantID: fixture.grantID, versions: .current)
            #expect(try Self.recordingURL(in: liveResources) == expected)
            #expect(try Self.recordingURL(in: archivedResources) == expected)
        }
    }
}


extension FrozenClinicalProjectionTests {
    /// Records each account characteristic for the fixture's participant and checks that its history retains it.
    private static func observe(
        _ observations: [AccountAttributeTests.Observation], fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            for observation in observations {
                try await AccountAttributeStore.observe(
                    observation,
                    sourceID: fixture.source.id,
                    proof: fixture.installation,
                    settings: AccountAttributeTests.settings(),
                    on: app.db
                )
            }
        }
        let sql = try #require(app.db as? any SQLDatabase)
        for observation in observations {
            let history = try await AccountAttributeStore.history(
                participantID: fixture.source.participantID, attribute: observation.attribute, at: Date(), on: sql
            )
            let retained = try #require(history.first)
            #expect(retained.observationID == UUID(uuidString: observation.observationId))
            #expect(retained.value.value == observation.value)
        }
    }

    /// Checks that `current` has the baseline's record versions, resource types and codes, and no trace of the observations.
    private static func expectSameClinicalExchange(
        _ current: FrozenTaskExportTests.Export,
        as baseline: FrozenTaskExportTests.Export,
        without observations: [AccountAttributeTests.Observation]
    ) throws {
        let baselineRecords = baseline.members.filter { $0.kind == .record }
        let currentRecords = current.members.filter { $0.kind == .record }
        try #require(baselineRecords.count == 1)
        #expect(currentRecords.map(\.versions) == baselineRecords.map(\.versions))
        let before = try clinicalResources(in: baseline.data)
        let after = try clinicalResources(in: current.data)
        try #require(before.contains { $0["resourceType"]?.string == "Observation" })
        #expect(after.map { $0["resourceType"]?.string } == before.map { $0["resourceType"]?.string })
        let beforeCodes = try before.map { try $0["code"]?.encoded() }
        let afterCodes = try after.map { try $0["code"]?.encoded() }
        #expect(afterCodes == beforeCodes)
        let archive = String(decoding: current.data, as: UTF8.self).lowercased()
        for observation in observations {
            #expect(!archive.contains(observation.observationId.lowercased()))
        }
        #expect(!archive.contains("2000-02-29"))
    }

    private static func capture(
        _ study: UUID, app: Application, bearer: String
    ) async throws -> (created: Data, export: FrozenTaskExportTests.Export) {
        let created = try await FrozenStudyExportTests.create(
            study: study,
            request: UUID(),
            app: app,
            bearer: bearer,
            scope: .init(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: true)
        )
        try #require(created.status == .ok)
        let manifest = try FrozenStudyExportTests.manifest(created)
        let path = "\(apiBasePath)/studies/\(study)/exports/\(manifest.id)"
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
        return (Data(created.body.readableBytesView), export)
    }

    /// The paged renderer must choose the same recording grant as the complete-record renderer.
    private static func captureMatchingCompleteRecordRenderer(
        _ study: UUID, app: Application, bearer: String
    ) async throws -> FrozenTaskExportTests.Export {
        let created = try await FrozenStudyExportTests.create(
            study: study,
            request: UUID(),
            app: app,
            bearer: bearer,
            scope: .init(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: true)
        )
        try #require(created.status == .ok)
        let job = try FrozenStudyExportTests.manifest(created).id.requireId()
        let storage = app.grove[ObjectStorageService.self]
        let reference = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
            try await FrozenArchiveRegenerationTests.renderAndRollBack(study: study, job: job, renderer: .completeRecord, app: app)
        }
        let export = try await FrozenTaskExportTests.execute("\(apiBasePath)/studies/\(study)/exports/\(job)", app: app, bearer: bearer)
        #expect(try await Data(collecting: reference.descriptor.download(from: storage), upTo: 64 * 1_024 * 1_024) == export.data)
        return export
    }

    private static func reproject(study: UUID, id: UUID, on app: Application) async throws -> Data {
        let actor = StudyExportOmissionCountTests.downloadResearcher
        let service = app.grove[StudyService.self]
        return try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: id)
            var records: [Data] = []
            _ = try await CompleteRecordRenderer.render(receipt, service: service, actor: actor, on: database) { _, record, _ in
                var bundle = record.projection.fields
                bundle["entry"] = .array(try (0..<record.projection.count).map(record.projection.entry))
                records.append(try StudyProjectionJSON.object(bundle).encoded())
            }
            try #require(records.count == 1)
            return try #require(records.first)
        }
    }

    private static func clinicalParts(in archive: Data) throws -> [TarArchiveFixture.ExtractedArchive.Entry] {
        try TarArchiveFixture.extract(archive).entries.filter { $0.path.hasPrefix("data/") && $0.path.hasSuffix(".ndjson") }
    }

    private static func clinicalResources(in archive: Data) throws -> [StudyProjectionJSON] {
        try clinicalParts(in: archive).flatMap { part in
            try part.bytes.split(separator: 0x0A).map { try StudyProjectionJSON.readResult(Data($0)) }
        }
    }

    private static func recordingURL(in resources: [StudyProjectionJSON]) throws -> String {
        let documents = resources.filter { $0["resourceType"]?.string == "DocumentReference" }
        try #require(documents.count == 1)
        let document = try #require(documents.first)
        return try #require(document["content"]?.array?.first?["attachment"]?["url"]?.string)
    }

    private static func attributeRecordingUnderNextRevision(
        _ fixture: StudyRecordingFixture, study: UUID, on app: Application, revision: Int = 2
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("""
            SELECT n.event_id FROM study_data_grants g JOIN clinical_event_nodes n ON n.id = g.node_id
            WHERE g.id = \(bind: fixture.grantID)
            """)
            .first())
        let eventID = try row.decode(column: "event_id", as: UUID.self)
        // The later consent must also cover a recording made before it was accepted.
        try await PublishedStudyFixtures.createPublishedStudy(
            on: app.db,
            studyId: study,
            revision: revision,
            collectionRequirements: [
                .init(
                    profile: CollectionObservationProfile.workout.rawValue,
                    sourceKind: .participantApp,
                    measurementWindow: .init(
                        calendar: .gregorian, timeZone: "UTC", start: .last(.init(_type: .last, components: .init(month: 6)))
                    ),
                    includeWorkoutRoutes: true,
                    sourceTypeIdentifier: "HKWorkoutTypeIdentifier"
                )
            ]
        )
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let consent = try await ClinicalEventStoreTests.acceptConsent(
                enrollmentID: fixture.source.enrollmentIDs[0], on: app, revision: revision
            )
            let receipt = try await ClinicalAttributionStore(database: app.db).attribute(
                eventID: eventID,
                sourceID: fixture.source.source.id,
                commandID: UUID(),
                targets: [.init(consentID: try consent.requireID(), outputFullURLs: [fixture.recording.declaration.outputFullUrl])],
                installation: fixture.source.installation
            )
            #expect(receipt.authorizedOutputCount == 1)
        }
    }
}


extension FrozenClinicalProjectionTests {
    /// Past the first sealed page, grants arrive in ID order. The link still uses the lowest revision's grant.
    @Test
    func pagedRecordingLinkUsesTheLowestRevisionGrant() async throws {
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"),
            validator: ClinicalEventBatchTests.validator(),
            grantorAuthority: FrozenStudyExportTests.live
        ) { app, token in
            let fixture = try await StudyRecordingFixture.prepare(on: app, token: token)
            let study = fixture.source.studyIDs[0]
            for revision in 2...130 {
                try await Self.attributeRecordingUnderNextRevision(fixture, study: study, on: app, revision: revision)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("""
                SELECT g.id FROM study_data_grants g
                WHERE g.study_id = \(bind: study) AND g.node_id = (SELECT node_id FROM study_data_grants WHERE id = \(bind: fixture.grantID))
                """)
                .all()
                .map { try $0.decode(column: "id", as: UUID.self) }
                .min())
            let reader = try await StudyRecordingFixture.readerToken(groups: Self.groups)
            let export = try await Self.captureMatchingCompleteRecordRenderer(study, app: app, bearer: reader)
            try #require(export.members.filter { $0.kind == .record }.map(\.publicationRevisions) == [Array(1...130)])
            let url = try Self.recordingURL(in: Self.clinicalResources(in: export.data))
            #expect(url == StudyRecordingLocation.path(studyID: study, grantID: fixture.grantID, versions: .current))
            if row != fixture.grantID {
                #expect(url != StudyRecordingLocation.path(studyID: study, grantID: row, versions: .current))
            }
        }
    }
}
