// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct SyntheticStudyScenarioTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Export = FrozenTaskExportTests

    @Test(.enabled(
        if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil,
        "Requires the isolated pinned full validator, PostgreSQL and S3"
    ))
    func bilingualStudyCollectsAndReplaysItsFrozenExport() async throws {
        try #require(Environment.get("TROVE_TEST_POSTGRES_PORT") != nil)
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        let port = try #require(Environment.get("TROVE_TEST_S3_PORT").flatMap(Int.init))
        try #require((1024...65535).contains(port))
        let configuration = S3ObjectStorageConfiguration(
            endpoint: "http://127.0.0.1:\(port)",
            accessKeyId: "trove_test",
            secretAccessKey: "trove_test",
            bucket: "trove-u23-test-\(UUID().uuidString.lowercased())",
            region: "us-east-1"
        )
        let registration = try ProviderFixture.registration(sourceTokens: ["getmeas:1"])
        let authority = GrantorAuthorityProvider { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: [TestApp.researcherRole],
                groups: ["/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator"]
            )
        }
        try await TestApp.withS3Storage(configuration: configuration) { storage in
            try await storage.ensureBucketExists()
            try await TestApp.withApp(storageProvider: storage, grantorAuthority: authority, providerRuntime: { app, authorization, studies in
                ProviderRuntime(
                    registrations: .init(
                        database: app.db,
                        clients: [
                            WithingsMeasurementClient(transport: .init { _, _, _, _ in throw ProviderFailure.unavailable }, limits: .standard)
                        ],
                        registrationIDs: [registration.id],
                        authorization: authorization,
                        studies: studies
                    ),
                    connections: nil
                )
            }) { app, researcher in
                var frozen: Export.Export?
                try await SyntheticStudyExportCLI.withConfigured(on: app) { cli in
                    frozen = try await Self.exercise(registration: registration, app: app, researcher: researcher, cli: cli)
                }
                try await Self.replayAfterRestart(#require(frozen), storage: configuration, authority: authority, app: app)
            }
        }
    }
}


extension SyntheticStudyScenarioTests {
    private static func exercise(
        registration: ProviderRegistration, app: Application, researcher: String?, cli: SyntheticStudyExportCLI?
    ) async throws -> Export.Export {
        try await ProviderRegistrationStore(database: app.db).configure(
            registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
        )
        let history = CollectionMeasurementWindow(
            calendar: .gregorian, timeZone: "UTC", start: .absolute(.init(_type: .absolute, date: Date().addingTimeInterval(-3600)))
        )
        let publication: Fixture.Publication?
        if let cli {
            let bearer = try #require(researcher)
            publication = { study, revision, candidate in
                try await cli.publish(study, revision: revision, candidate: candidate, bearer: bearer)
            }
        } else {
            publication = nil
        }
        let assignment = try await Fixture.assign(
            app: app,
            researcher: researcher,
            dueOnEnrollment: true,
            collectionRequirements: [
                .nativeHeartRate(measurementWindow: history),
                .init(
                    profile: CollectionObservationProfile.bodyWeight.rawValue,
                    sourceKind: .serverWorker,
                    measurementWindow: history,
                    providerRegistrationID: registration.id,
                    sourceTypeIdentifier: "getmeas:1"
                )
            ],
            publication: publication
        )
        let owner = try await Fixture.token()
        let receipt = try await Self.completeGermanTask(assignment, bearer: owner, on: app)
        let english = try await Self.completeEnglishTask(assignment, on: app)
        let coordinator = try await Export.exporter()
        try await Self.checkAdherence(assignment, receipts: [receipt, english], bearer: coordinator, on: app)

        let installation = UUID()
        let source = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await app.grove[SourceBindingService.self].registerSource(registrationID: installation)
        }
        let native = NativeUpload(bearer: owner, source: source, installation: installation, consent: assignment.consent)
        let measuredAt = Date().addingTimeInterval(-30)
        let accepted = try await native.upload(measuredAt: measuredAt, sequence: 50, on: app)
        try #require(accepted.status == .ok)
        let sample = try Fixture.decode(Components.Schemas.EventReceipt.self, from: accepted)
        #expect(UUID(uuidString: sample.sourceId) == source.id && sample.nodeCount > 0)
        try await Self.collectWithings(assignment, registration: registration, on: app)

        try await Self.checkCollectionClosure(assignment, measuredAt: measuredAt, native: native, researcher: researcher, on: app)
        return try await Self.checkFrozenExport(assignment, receipts: [receipt, english], bearer: coordinator, cli: cli, on: app)
    }

    private static func completeGermanTask(
        _ assignment: Fixture.Assignment, bearer: String, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let task = assignment.task
        let session = try await Fixture.startHTTPSession(task, owner: bearer, language: "de", on: app)
        let response = try Fixture.response(for: session)
        let accepted = try await Fixture.completeHTTP(task.id, session: session, bytes: response, bearer: bearer, command: UUID(), on: app)
        try #require(accepted.status == .ok)
        let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: accepted)
        #expect(receipt.taskId == task.id && receipt.subjectIdentifier.value == task.enrollmentId)
        #expect(receipt.language.rawValue == "de" && receipt.questionnaireSHA256 == task.sha256)
        #expect(receipt.responseSHA256 == FHIRValidationClient.digest(response) && UUID(uuidString: receipt.consentId) == assignment.consent)
        return receipt
    }

    private static func checkAdherence(
        _ assignment: Fixture.Assignment, receipts: [Components.Schemas.TaskCompletionReceipt], bearer: String, on app: Application
    ) async throws {
        var items: [Components.Schemas.ParticipantTaskOccurrence] = []
        var cursor: String? = ""
        while let after = cursor {
            let query = after.isEmpty ? "limit=100" : "limit=100&after=\(after)"
            let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(assignment.study)/tasks?\(query)") { $0.bearerAuth(bearer) }
            try #require(response.status == .ok)
            let page = try Fixture.decode(Components.Schemas.StudyTaskPage.self, from: response)
            items += page.items
            cursor = page.nextAfter
        }
        for receipt in receipts {
            let task = try #require(items.first { $0.id == receipt.taskId })
            #expect(task.state == .completed && task.resultReferences == [receipt.id] && task.enrollmentId == receipt.subjectIdentifier.value)
        }
        #expect(items.first { $0.id == assignment.task.id }?.enrollmentId == assignment.task.enrollmentId)
    }

    private static func collectWithings(_ assignment: Fixture.Assignment, registration: ProviderRegistration, on app: Application) async throws {
        let authorization = ProviderFixture.Authorization()
        let connections = try ProviderFixture.service(on: app, authorization: authorization)
        let connection = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let intent = try await connections.start(registrationID: registration.id, redirectID: "native")
            return try await connections.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-code")
        }
        #expect(connection.acceptedThrough == nil)
        let prepared = try ProviderIngestionFixture.Prepared(
            connection: connection, enrollmentIDs: [assignment.task.enrollmentId.requireId()], studyIDs: [assignment.study], vault: connections.vault
        )
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up))
        let measuredAt = now.addingTimeInterval(-30) // The synthetic provider reports whole seconds.
        let upstream = ProviderIngestionFixture.Upstream(measuredAt: measuredAt)
        let worker = try ProviderIngestionFixture.worker(
            on: app, prepared: prepared, authorization: authorization, upstream: upstream, validator: FHIRValidationClient(application: app)
        )
        let store = ProviderWorkerStore(database: app.db, registrationIDs: [registration.id], minimumDispatchInterval: 5)
        try #require(try await ProviderWorkerService(store: store, workers: [.withings: worker]).tick(now: now))
        #expect(await upstream.requests == 1)
        #expect(await authorization.exchanges == 1)
        let statuses = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await connections.statuses() }
        let status = try #require(statuses.first { $0.id == connection.id })
        let acceptedThrough = try #require(status.acceptedThrough)
        #expect(status.state == .active && status.lastSuccessfulFetch != nil)
        #expect(status.collectionAttempt?.sourceTypeIdentifier == "getmeas:1" && status.collectionAttempt?.outcome == .accepted)
        #expect(measuredAt < acceptedThrough)
        #expect(acceptedThrough <= now)
    }

    private static func checkFrozenExport(
        _ assignment: Fixture.Assignment,
        receipts: [Components.Schemas.TaskCompletionReceipt],
        bearer: String,
        cli: SyntheticStudyExportCLI?,
        on app: Application
    ) async throws -> Export.Export {
        let request = UUID()
        let (path, export): (String, Export.Export)
        if let cli {
            path = try await cli.capture(assignment.study, request: request, bearer: bearer)
            export = try await Export.execute(path, app: app, bearer: bearer)
            try await cli.verify(assignment.study, request: request, exportID: export.manifest.id, bearer: bearer)
        } else {
            path = try await Export.create(assignment.study, app: app, bearer: bearer, request: request)
            export = try await Export.execute(path, app: app, bearer: bearer)
        }
        try FrozenStudyExportTests.checkArchive(export.data, manifest: export.manifest)
        let definitions = export.members.filter { $0.kind == .definitions }
        #expect(definitions.map(\.publicationRevisions) == [[assignment.task.revision]])
        for receipt in receipts {
            let task = try #require(export.members.first { $0.bundleId == receipt.taskId })
            #expect(task.kind == .task && task.taskStatus == .completed && task.subjectId == receipt.subjectIdentifier.value)
        }
        let clinical = export.members.filter { $0.kind == .record }
        #expect(clinical.count == 3 && clinical.allSatisfy { $0.subjectId == assignment.task.enrollmentId })
        let profiles = Set(clinical.flatMap(\.outputs).flatMap(\.sourceProfiles))
        #expect(profiles.contains(CollectionObservationProfile.heartRate.rawValue))
        #expect(profiles.contains(CollectionObservationProfile.bodyWeight.rawValue))
        try Self.checkArchiveContent(export, task: assignment.task, receipts: receipts)

        let replayPath = try await Export.create(assignment.study, app: app, bearer: bearer, request: request)
        #expect(replayPath == path)
        let replay = try await Export.execute(replayPath, app: app, bearer: bearer)
        #expect(replay.manifest == export.manifest && replay.members == export.members && replay.data == export.data)
        return export
    }

    private static func canonicals(_ task: StudyProjectionJSON) -> [String] {
        task["input"]?.array?.compactMap { $0["valueCanonical"]?.string } ?? []
    }

    /// Each administration language keeps the same instrument, linkIds and answer identities.
    private static func checkArchiveContent(
        _ export: Export.Export, task: TaskOccurrenceStore.Item, receipts: [Components.Schemas.TaskCompletionReceipt]
    ) throws {
        let lines = try FrozenStudyExportTests.lines(export.data)
        let germanTask = try #require(FrozenStudyExportTests.task(lines, id: task.id).resources.first)
        for receipt in receipts {
            let line = try FrozenStudyExportTests.task(lines, id: receipt.taskId)
            let exportedTask = try #require(line.resources.first)
            let response = try #require(line.resources.last)
            #expect(line.resources.count == 2 && exportedTask["status"]?.string == "completed")
            #expect(response["resourceType"]?.string == "QuestionnaireResponse" && response["language"]?.string == receipt.language.rawValue)
            #expect(response["id"]?.string == receipt.id.lowercased())
            let items = try #require(response["item"]?.array)
            #expect(items.compactMap { $0["linkId"]?.string } == ["visited", "drink"])
            let visited = try #require(items.first?["answer"]?.array?.first?["valueBoolean"])
            #expect(try JSONDecoder().decode(Bool.self, from: visited.encoded()))
            #expect(items.last?["answer"]?.array?.first?["valueCoding"]?["code"]?.string == "coffee")
            #expect(Self.canonicals(exportedTask) == Self.canonicals(germanTask) && !Self.canonicals(germanTask).isEmpty)
        }
        try FrozenStudyExportTests.checkPublishedQuestionnaire(in: export.data, assignment: task, task: germanTask)

        let entries = try TarArchiveFixture.extract(export.data).entries
        let observations = try entries.filter { $0.path.hasPrefix("data/Observation/") }.flatMap { entry in
            try entry.bytes.split(separator: 0x0A).map { try StudyProjectionJSON.readResult(Data($0)) }
        }
        #expect(observations.count == 3)
        for (code, unit, value, count) in [("8867-4", "/min", 73.0, 2), ("29463-7", "kg", 72.5, 1)] {
            let matching = observations.filter { observation in
                observation["code"]?["coding"]?.array?.contains { $0["code"]?.string == code } == true
            }
            #expect(matching.count == count)
            for observation in matching {
                let quantity = try #require(observation["valueQuantity"])
                #expect(quantity["code"]?.string == unit)
                let encodedValue = try #require(quantity["value"]).encoded()
                #expect(try JSONDecoder().decode(Double.self, from: encodedValue) == value)
            }
        }
    }
}


extension SyntheticStudyScenarioTests {
    private struct NativeUpload {
        let bearer: String
        let source: SourceBinding
        let installation: UUID
        let consent: UUID

        func upload(measuredAt: Date, sequence: UInt64, on app: Application) async throws -> TestingHTTPResponse {
            let nativeID = UUID().uuidString.lowercased()
            let original = try ImmutablePointEventFixture.bytes(
                source: source, effectiveAt: measuredAt, fixtureURL: NativeIdentifierFixture.healthKitURL(), sequence: sequence, recordID: nativeID
            )
            let system = try Components.Schemas.ParticipantSource(source).nativeRecordIdentifierSystem()
            let bytes = try NativeIdentifierFixture.adding([["system": system.rawValue, "value": nativeID]], to: original)
            let projected = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-framing-only")
            let input = Components.Schemas.EventSubmission(eventBase64: bytes.base64EncodedString(), targets: [
                .init(consentId: consent.uuidString, outputFullUrls: projected.outputs.map(\.fullURL))
            ])
            return try await app.sendRequest(.POST, "\(apiBasePath)/participant/sources/\(source.id)/events") { request in
                request.bearerAuth(bearer)
                request.sourceInstallation(installation)
                try request.encodeJSONBody(input)
            }
        }
    }

    private static func checkCollectionClosure(
        _ assignment: Fixture.Assignment, measuredAt: Date, native: NativeUpload, researcher: String?, on app: Application
    ) async throws {
        let study = assignment.study
        let paused = try await StudyLifecycleFixture.apply(.pause, study: study, researcher: researcher, on: app)
        #expect(paused.state.execution == .paused && paused.state.dataCollectionClosedAt == nil)

        let open = try await native.upload(measuredAt: measuredAt, sequence: 51, on: app)
        try #require(open.status == .ok)
        let storedEvents = try await Fixture.count("clinical_events", on: app)
        let storedGrants = try await Fixture.count("study_data_grants", on: app)
        #expect(storedEvents == 3 && storedGrants == 3)

        let closed = try await StudyLifecycleFixture.apply(.closeDataCollection, study: study, researcher: researcher, on: app)
        #expect(closed.state.execution == .closed && closed.state.recruitment == .closed)
        #expect(closed.state.version == paused.state.version + 1)
        let closedAt = try #require(closed.state.dataCollectionClosedAt)
        #expect(measuredAt < closedAt)
        let history = try await StudyLifecycleFixture.history(study, researcher: researcher, on: app)
        #expect(history.transitions.map(\.command) == [.closeDataCollection, .pause])

        let refused = try await native.upload(measuredAt: measuredAt, sequence: 52, on: app)
        try #require(refused.status == .gone)
        let problem = try Fixture.decode(Components.Schemas.ProblemDetails.self, from: refused)
        #expect(problem.title == "Data Collection Closed")
        #expect(try await Fixture.count("clinical_events", on: app) == storedEvents)
        #expect(try await Fixture.count("study_data_grants", on: app) == storedGrants)
        try await Self.checkRefusalAudit(assignment, on: app)
    }

    private static func checkRefusalAudit(_ assignment: Fixture.Assignment, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT target_id, target_version FROM audit_events
            WHERE study_id = \(bind: assignment.study) AND action = 'study.data.refused'
            """)
            .all()
        try #require(rows.count == 1)
        let row = try #require(rows.first)
        #expect(try row.decode(column: "target_id", as: UUID.self) == assignment.consent)
        #expect(try row.decode(column: "target_version", as: String.self) == String(assignment.task.revision))
    }
}


extension SyntheticStudyScenarioTests {
    /// A second participant takes the same published instrument in English.
    private static func completeEnglishTask(
        _ assignment: Fixture.Assignment, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let subject = "english-participant"
        try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        let task = try await AuthContext.$current.withValue(StudyLifecycleFixture.participant(subject)) {
            let enrollment = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: assignment.study, invitationCode: nil)
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment.requireID(), on: app)
            let page = try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment.requireID(), cursor: nil, limit: 100)
            return try #require(page.items.first { $0.scheduleId == assignment.task.scheduleId })
        }
        let bearer = try await Fixture.token(subject: subject)
        let session = try await Fixture.startHTTPSession(task, owner: bearer, language: "en-US", on: app)
        let response = try Fixture.response(for: session, identifier: "synthetic-english")
        let accepted = try await Fixture.completeHTTP(task.id, session: session, bytes: response, bearer: bearer, command: UUID(), on: app)
        try #require(accepted.status == .ok)
        let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: accepted)
        #expect(receipt.taskId == task.id && receipt.subjectIdentifier.value == task.enrollmentId)
        #expect(task.enrollmentId != assignment.task.enrollmentId && task.sha256 == assignment.task.sha256)
        #expect(receipt.language.rawValue == "en-US" && receipt.questionnaireSHA256 == assignment.task.sha256)
        #expect(receipt.responseSHA256 == FHIRValidationClient.digest(response))
        return receipt
    }

    /// A new application on the same database and object storage serves the frozen export unchanged.
    private static func replayAfterRestart(
        _ export: Export.Export, storage: S3ObjectStorageConfiguration, authority: GrantorAuthorityProvider, app: Application
    ) async throws {
        let bearer = try await Export.exporter()
        try await TestDatabase.withRestartedApplication(app) { restarted in
            let reopened = try S3ObjectStorageProvider(application: restarted, config: storage)
            do {
                try await configureServices(
                    for: restarted,
                    storageProvider: reopened,
                    validator: FHIRValidationClient(application: restarted),
                    sourceKeyring: TestApp.sourceKeyring(),
                    grantorAuthority: authority,
                    studyCanonicalBase: TestApp.studyCanonicalBase
                )
                _ = try await TestApp.configureTransport(for: restarted)
                let manifest = try await restarted.sendRequest(.GET, export.path) { $0.bearerAuth(bearer) }
                try #require(manifest.status == .ok)
                #expect(try FrozenStudyExportTests.manifest(manifest) == export.manifest)
                #expect(try await Export.index(export.path, app: restarted, bearer: bearer) == export.members)
                let download = try await restarted.sendRequest(.GET, export.path + "/download") { $0.bearerAuth(bearer) }
                try #require(download.status == .ok)
                #expect(Data(download.body.readableBytesView) == export.data)
                try await SyntheticStudyExportCLI.withConfigured(on: restarted) { cli in
                    if let cli {
                        let downloaded = try await cli.download(export.manifest, bearer: bearer)
                        #expect(downloaded == export.data)
                    }
                }
            } catch {
                try? await reopened.shutdown()
                throw error
            }
            try await reopened.shutdown()
        }
    }
}
