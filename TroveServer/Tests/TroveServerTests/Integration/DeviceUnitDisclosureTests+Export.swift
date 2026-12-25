//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveFHIRContract
import GroveSensorKitFHIR
import SQLKit
import Testing
import TroveAPIClient
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


extension DeviceUnitDisclosureTests {
    private static func grantUnderEveryRevision(
        _ event: ValidatedExchangeEvent, fixture: ClinicalEventStoreTests.Fixture, through last: Int, app: Application
    ) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await ClinicalEventStore(database: app.db).accept(
                event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
            )
            for revision in 2...last {
                try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: fixture.studyIDs[0])
                let consent = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: fixture.enrollmentIDs[0], on: app, revision: revision)
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event,
                    sourceID: fixture.source.id,
                    targets: [.init(consentID: try consent.requireID(), outputFullURLs: event.outputs.map(\.fullURL))],
                    installation: fixture.installation
                )
            }
        }
    }

    /// More than one sealed grant page: the streamed Provenance carries the receiving policy and the unit facts stay.
    @Test
    func pagedFrozenArchiveCarriesUnitFactsLikeTheCompleteRecordRenderer() async throws {
        let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]
        try await TestApp.withApp(token: .researcher(groups: groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            // Later consents must also cover the record, which was measured before they were accepted.
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app,
                measurementWindow: .init(calendar: .gregorian, timeZone: "UTC", start: .oldestSample(.init(_type: .oldestSample))),
                deviceUnitStudies: [0]
            )
            let bytes = try Self.record(source: fixture.source)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
            let study = fixture.studyIDs[0]
            let last = StudyExportCaptureStore.grantsPerPage / event.outputs.count + 2
            try await Self.grantUnderEveryRevision(event, fixture: fixture, through: last, app: app)
            let bearer = try #require(token)
            let scope = Components.Schemas.FrozenExportScope(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false)
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer, scope: scope)
            try #require(created.status == .ok)
            let job = try FrozenStudyExportTests.manifest(created).id.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            let root = try #require(try await sql.raw("SELECT grant_page_count FROM study_export_jobs WHERE id = \(bind: job)").first())
            try #require(try root.decode(column: "grant_page_count", as: Int.self) > 0)
            let reference = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                try await FrozenArchiveRegenerationTests.renderAndRollBack(study: study, job: job, renderer: .completeRecord, app: app)
            }
            let export = try await FrozenTaskExportTests.execute("\(apiBasePath)/studies/\(study)/exports/\(job)", app: app, bearer: bearer)
            let storage = app.grove[ObjectStorageService.self]
            #expect(try await Data(collecting: reference.descriptor.download(from: storage), upTo: 64 * 1_024 * 1_024) == export.data)
            let text = String(decoding: export.data, as: UTF8.self)
            for value in try Self.unitFacts(bytes) {
                #expect(text.contains(value), "\(value) reaches the receiving study")
            }
            #expect(!text.contains(StudyDeviceUnitDisclosure.withheldPolicy))
        }
    }

    @Test
    func frozenArchivesCarryUnitFactsLikeTheCompleteRecordRenderer() async throws {
        let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]
        try await TestApp.withApp(token: .researcher(groups: groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, deviceUnitStudies: [0])
            let bytes = try Self.record(source: fixture.source)
            let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                )
            }
            let bearer = try #require(token)
            for (index, receives) in [(0, true), (1, false)] {
                let study = fixture.studyIDs[index]
                let scope = Components.Schemas.FrozenExportScope(tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false)
                let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer, scope: scope)
                try #require(created.status == .ok)
                let job = try FrozenStudyExportTests.manifest(created).id.requireId()
                let reference = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await FrozenArchiveRegenerationTests.renderAndRollBack(study: study, job: job, renderer: .completeRecord, app: app)
                }
                let export = try await FrozenTaskExportTests.execute("\(apiBasePath)/studies/\(study)/exports/\(job)", app: app, bearer: bearer)
                let storage = app.grove[ObjectStorageService.self]
                #expect(try await Data(collecting: reference.descriptor.download(from: storage), upTo: 64 * 1_024 * 1_024) == export.data)
                let text = String(decoding: export.data, as: UTF8.self)
                for value in try Self.unitFacts(bytes) {
                    #expect(text.contains(value) == receives, "\(value) follows the publication's unit disclosure")
                }
            }
        }
    }

    /// The sealed export contains the unit facts, so a later grant that withholds them refuses it.
    @Test
    func aLaterRevisionThatWithholdsRefusesAPreparedExport() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: FrozenStudyExportTests.live
        ) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app,
                measurementWindow: .init(calendar: .gregorian, timeZone: "UTC", start: .oldestSample(.init(_type: .oldestSample))),
                deviceUnitStudies: [0]
            )
            let event = try FHIRPointProjection.project(validatedBytes: Self.record(source: fixture.source), validatorIdentity: "test-only")
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                )
            }
            let bearer = try #require(token)
            let path = try await FrozenTaskExportTests.create(fixture.studyIDs[0], app: app, bearer: bearer)
            _ = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            try await Self.grantUnderAWithholdingRevision(study: fixture.studyIDs[0], source: fixture, app: app)
            for part in ["", "/records", "/download"] {
                let read = try await app.sendRequest(.GET, path + part) { $0.bearerAuth(bearer) }
                #expect(read.status == .forbidden)
            }
        }
    }
}
