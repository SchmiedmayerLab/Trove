// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


extension SyntheticStudyScenarioTests {
    static func withApplication<Value>(
        storage configuration: S3ObjectStorageConfiguration,
        authority: GrantorAuthorityProvider,
        registration: ProviderRegistration? = nil,
        _ operation: (Application, String) async throws -> Value
    ) async throws -> Value {
        try #require(Environment.get("DATABASE_HOST") == "127.0.0.1")
        try #require(Environment.get("DATABASE_USERNAME") == "trove_serving")
        let app = try await TestApp.makeApplication()
        var storage: S3ObjectStorageProvider?
        let value: Value
        do {
            let provider = try S3ObjectStorageProvider(application: app, config: configuration)
            storage = provider
            if registration != nil { try await provider.ensureBucketExists() }
            try DatabaseConfiguration.postgres.configure(for: app)
            try await DatabaseRuntimePrivileges.validate(on: app.db, mode: .serving, taskObservationFinalization: true)
            let keyring = try SourceIdentityKeyring.load(file: #require(Environment.get("SOURCE_IDENTITY_KEYRING_FILE")))
            let runtime: (@Sendable (AuthorizationService, StudyRepository) -> ProviderRuntime)? = registration.map { registration in
                { @Sendable authorization, studies in
                    Self.providerRuntime(registration: registration, authorization: authorization, studies: studies, on: app)
                }
            }
            let validator = try FHIRValidationClient(application: app)
            _ = try validator.requireIdentity()
            try await configureServices(
                for: app,
                storageProvider: provider,
                validator: validator,
                sourceKeyring: keyring,
                grantorAuthority: authority,
                studyCanonicalBase: TestApp.studyCanonicalBase,
                providerRuntime: runtime
            )
            let keys = try await TestApp.configureTransport(for: app)
            let researcher = try await TestApp.signToken(
                keys: keys, subject: "researcher-test-user", roles: [TestApp.researcherRole], groups: ["/Test Group/admin"]
            )
            value = try await operation(app, researcher)
            try await provider.shutdown()
            storage = nil
        } catch {
            try? await storage?.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        return value
    }

    static func providerRuntime(
        registration: ProviderRegistration, authorization: AuthorizationService, studies: StudyRepository, on app: Application
    ) -> ProviderRuntime {
        let client = WithingsMeasurementClient(
            transport: .init { _, _, _, _ in throw ProviderFailure.unavailable }, limits: .standard
        )
        return ProviderRuntime(
            registrations: .init(
                database: app.db, clients: [client], registrationIDs: [registration.id], authorization: authorization, studies: studies
            ),
            connections: nil
        )
    }

    static func replayStandardFixtureAfterRestart(
        _ export: FrozenTaskExportTests.Export, storage: S3ObjectStorageConfiguration, authority: GrantorAuthorityProvider, app: Application
    ) async throws {
        let bearer = try await FrozenTaskExportTests.exporter()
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
                try await Self.checkRestartedExport(export, bearer: bearer, on: restarted)
            } catch {
                try? await reopened.shutdown()
                throw error
            }
            try await reopened.shutdown()
        }
    }

    static func checkRestartedExport(_ export: FrozenTaskExportTests.Export, bearer: String, on restarted: Application) async throws {
        let manifest = try await restarted.sendRequest(.GET, export.path) { $0.bearerAuth(bearer) }
        try #require(manifest.status == .ok)
        #expect(try FrozenStudyExportTests.manifest(manifest) == export.manifest)
        #expect(try await FrozenTaskExportTests.index(export.path, app: restarted, bearer: bearer) == export.members)
        let download = try await restarted.sendRequest(.GET, export.path + "/download") { $0.bearerAuth(bearer) }
        try #require(download.status == .ok)
        #expect(Data(download.body.readableBytesView) == export.data)
        try await SyntheticStudyExportCLI.withConfigured(on: restarted) { cli in
            if let cli {
                let downloaded = try await cli.download(export.manifest, bearer: bearer)
                #expect(downloaded == export.data)
            }
        }
    }
}


extension SyntheticStudyScenarioTests {
    private struct Custody: Encodable {
        let completion: UUID
        let event: UUID
        let responseSHA: String
        let questionnaireSHA: String
        let exchangeSHA: String
    }

    static func finalizeHomeVitals(_ completion: HomeVitals, on app: Application) async throws -> Data {
        let directory = URL(
            fileURLWithPath: try #require(Environment.get("TROVE_TEST_DRAIN_EVIDENCE_DIR")), isDirectory: true
        )
        let completionID = try completion.receipt.id.requireId()
        let sql = try #require(app.db as? any SQLDatabase)
        let queue = try await sql.raw("SELECT completion_id, clinical_event_id FROM task_observation_derivations").all()
        try #require(queue.count == 1)
        let pending = try #require(queue.first)
        let queuedID = try pending.decode(column: "completion_id", as: UUID.self)
        let pendingEvent = try pending.decode(column: "clinical_event_id", as: UUID?.self)
        try #require(queuedID == completionID && pendingEvent == nil)
        try Data((queuedID.uuidString.lowercased() + "\n").utf8)
            .write(to: directory.appending(path: "bilingual-pending.txt"), options: .withoutOverwriting)

        let output = try await SyntheticStudyExportCLI.drainReceipts(output: directory.appending(path: "bilingual-drain.log"))
        try #require(output.split(separator: "\n").contains { $0.hasPrefix("Task observation drain committed=1 ") })

        let committed = try await sql.raw("""
            SELECT d.completion_id, h.id, h.raw_bytes, h.raw_sha256, h.validator_identity
            FROM task_observation_derivations d LEFT JOIN clinical_events h
                ON h.id = d.clinical_event_id AND h.source_id = d.source_id
            """)
            .all()
        try #require(committed.count == 1)
        let row = try #require(committed.first)
        try #require(try row.decode(column: "completion_id", as: UUID.self) == queuedID)
        let bytes = try row.decode(column: "raw_bytes", as: Data.self)
        let digest = FHIRValidationClient.digest(bytes)
        try #require(try row.decode(column: "raw_sha256", as: String.self) == digest)
        try #require(try row.decode(column: "validator_identity", as: String.self) == Environment.get("FHIR_VALIDATOR_IDENTITY"))
        let custody = try Custody(
            completion: completionID,
            event: row.decode(column: "id", as: UUID.self),
            responseSHA: completion.receipt.responseSHA256,
            questionnaireSHA: completion.receipt.questionnaireSHA256,
            exchangeSHA: digest
        )
        try JSONEncoder().encode(custody).write(to: directory.appending(path: "bilingual-custody.json"), options: .withoutOverwriting)
        return bytes
    }

    static func checkLiveWeights(study: UUID, bearer: String, custody: Data, on app: Application) async throws {
        let task = Components.Schemas.StudyDataSourceRepository.questionnaireResponse
        let provider = Components.Schemas.StudyDataSourceRepository.withings
        let coding = "codeSystem=http%3A%2F%2Floinc.org&code="
        let taskSource = "sourceRepository=\(task.rawValue)"
        let weight = "29463-7"
        let pressure = "85354-9"
        let privateIDs = try privateWriterAndResponseIDs(custody)

        let mixed = try await liveRecords(study: study, query: coding + weight, bearer: bearer, on: app)
        try #require(mixed.count == 2 && Set(mixed.compactMap(\.sourceRepository)) == [provider, task])
        for record in mixed {
            let observations = try liveObservations(record, privateIDs: record.sourceRepository == task ? privateIDs : [])
            #expect(try loincCodes(observations) == [weight])
        }

        let fromProvider = try await liveRecords(
            study: study, query: coding + weight + "&sourceRepository=\(provider.rawValue)", bearer: bearer, on: app
        )
        try #require(fromProvider.map(\.sourceRepository) == [provider])
        #expect(try loincCodes(liveObservations(#require(fromProvider.first), privateIDs: [])) == [weight])

        let allTask = try await liveRecords(study: study, query: taskSource, bearer: bearer, on: app)
        try #require(allTask.map(\.sourceRepository) == [task])
        #expect(try loincCodes(liveObservations(#require(allTask.first), privateIDs: privateIDs)) == [pressure, weight].sorted())

        let taskWeight = try await liveRecords(study: study, query: taskSource + "&" + coding + weight, bearer: bearer, on: app)
        try #require(taskWeight.map(\.sourceRepository) == [task])
        #expect(try loincCodes(liveObservations(#require(taskWeight.first), privateIDs: privateIDs)) == [weight])

        let unmatched = try await liveRecords(study: study, query: taskSource + "&" + coding + "8867-4", bearer: bearer, on: app)
        #expect(unmatched.isEmpty)
    }

    private static func liveRecords(study: UUID, query: String, bearer: String, on app: Application) async throws
        -> [Components.Schemas.StudyDataRecord] {
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/data?\(query)") { $0.bearerAuth(bearer) }
        try #require(response.status == .ok)
        let page = try TaskCompletionFixture.decode(Components.Schemas.StudyDataPage.self, from: response)
        try #require(page.nextBefore == nil)
        return page.records
    }

    private static func privateWriterAndResponseIDs(_ bytes: Data) throws -> Set<String> {
        let entries = try #require(StudyProjectionJSON.readResult(bytes)["entry"]?.array)
        let devices = entries.filter { $0["resource"]?["resourceType"]?.string == "Device" }
        let responses = entries.filter { $0["resource"]?["resourceType"]?.string == "QuestionnaireResponse" }
        try #require(!devices.isEmpty && responses.count == 1)
        var identifiers: Set<String> = []
        for entry in devices + responses {
            identifiers.insert(try #require(entry["fullUrl"]?.string))
            let resource = try #require(entry["resource"])
            if let id = resource["id"]?.string {
                identifiers.insert(id)
                if let type = resource["resourceType"]?.string { identifiers.insert("\(type)/\(id)") }
            }
            let values = resource["identifier"]?.array ?? [resource["identifier"]].compactMap { $0 }
            identifiers.formUnion(values.compactMap { $0["value"]?.string })
        }
        return identifiers
    }

    private static func liveObservations(_ record: Components.Schemas.StudyDataRecord, privateIDs: Set<String>) throws -> [StudyProjectionJSON] {
        let bytes = try #require(Data(base64Encoded: record.bundleBase64))
        let bundle = try StudyProjectionJSON.readResult(bytes)
        let entries = try #require(bundle["entry"]?.array)
        if !privateIDs.isEmpty { #expect(!exposesWriterOrResponse(bundle, privateIDs: privateIDs)) }
        let observations = entries.compactMap { $0["resource"] }.filter { $0["resourceType"]?.string == "Observation" }
        try #require(observations.count == record.outputs.count)
        return observations
    }

    private static func exposesWriterOrResponse(_ value: StudyProjectionJSON, privateIDs: Set<String>) -> Bool {
        switch value {
        case .object(let fields):
            if let resource = fields["resourceType"]?.string, ["Task", "QuestionnaireResponse", "Device", "DeviceMetric"].contains(resource) {
                return true
            }
            if let reference = fields["reference"]?.string, reference.split(separator: "/").contains("QuestionnaireResponse") {
                return true
            }
            return fields.values.contains { exposesWriterOrResponse($0, privateIDs: privateIDs) }
        case .array(let values):
            return values.contains { exposesWriterOrResponse($0, privateIDs: privateIDs) }
        case .scalar:
            return value.string.map(privateIDs.contains) ?? false
        }
    }

    private static func loincCodes(_ observations: [StudyProjectionJSON]) throws -> [String] {
        let codes = try observations.map { observation in
            let codes = (observation["code"]?["coding"]?.array ?? []).compactMap {
                $0["system"]?.string == "http://loinc.org" ? $0["code"]?.string : nil
            }
            try #require(codes.count == 1)
            return try #require(codes.first)
        }
        return codes.sorted()
    }
}
