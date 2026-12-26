// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension SyntheticStudyScenarioTests {
    struct HomeVitals {
        private typealias Fixture = TaskCompletionFixture

        enum ClinicalScope {
            case none, pressureOnly, weightAndPressure
        }

        let receipt: Components.Schemas.TaskCompletionReceipt
        private let assignment: Fixture.Assignment
        private let version: Int64
        private let bytes: Data

        var acceptedCompletion: SyntheticStudyExportCLI.AcceptedCompletion {
            .init(receipt: receipt, version: version, homeVitals: true)
        }

        static func questionnaire() throws -> Data {
            let questionnaire = try resource("questionnaire")
            try #require(FHIRValidationClient.digest(questionnaire) == "fd68456d2a4fda9319854e2040ce4cba2516c1ee409e1cd787aae48fc5ba876e")
            return questionnaire
        }

        static func complete(
            in primary: TaskCompletionFixture.Assignment, questionnaire: Data, bearer: String, on app: Application
        ) async throws -> Self {
            let digest = FHIRValidationClient.digest(questionnaire)
            let task = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let snapshot = try await Fixture.drain(service, enrollment: primary.task.enrollmentId.requireId(), from: nil)
                let task = try #require(snapshot.items.sorted { $0.dueAt < $1.dueAt }.first { $0.sha256 == digest })
                let german = try #require(LanguageTag(rawValue: "de"))
                try #require(await Fixture.refuses(.conflict) {
                    try await service.startTaskSession(task: task.id, tag: "\"\(task.version)\"", language: german)
                })
                return task
            }
            try #require(task.enrollmentId == primary.task.enrollmentId && task.revision == primary.task.revision)
            try #require(task.componentId != primary.task.componentId && task.administrationLanguages == ["en-US"])
            try #require(task.dueAt <= TaskClock.now())
            let assignment = Fixture.Assignment(task: task, consent: primary.consent, study: primary.study, checkpoint: primary.checkpoint)
            return try await completeAssigned(assignment, bearer: bearer, on: app)
        }

        static func completeAssigned(
            _ assignment: TaskCompletionFixture.Assignment, bearer: String, on app: Application
        ) async throws -> Self {
            let (receipt, bytes) = try await completeHomeVitals(assignment, bearer: bearer, on: app)
            let version = try await checkRetainedHomeVitals(receipt, bytes: bytes, studyID: assignment.study, on: app)
            return .init(receipt: receipt, assignment: assignment, version: version, bytes: bytes)
        }

        private static func resource(_ name: String) throws -> Data {
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "HomeVitals"))
            return try Data(contentsOf: url)
        }

        private static func completeHomeVitals(
            _ assignment: Fixture.Assignment, bearer: String, on app: Application
        ) async throws -> (Components.Schemas.TaskCompletionReceipt, Data) {
            let session = try await Fixture.startHTTPSession(assignment.task, owner: bearer, language: "en-US", on: app)
            let template = try resource("questionnaire-response")
            try #require(FHIRValidationClient.digest(template) == "4f11aa76744df15106d9624b32351c291ffa93df059b6177c660890506a49e9e")
            // Use the study fixture's Identifier systems before admitting the response under normal FHIR URL policy.
            let exampleSystem = "https://study.example.org/fhir/NamingSystem/"
            let siteSystem = "https://site.trove.test/fhir/NamingSystem/"
            let source = String(decoding: template, as: UTF8.self)
            try #require(source.components(separatedBy: exampleSystem).count == 3)
            let submitted = Data(source.replacingOccurrences(of: exampleSystem, with: siteSystem).utf8)
            var body = try #require(JSONSerialization.jsonObject(with: submitted) as? [String: Any])
            // Bind the example to the authenticated session. Its answers and writer context come from the guide.
            let actor: [String: Any] = [
                "type": "Patient", "identifier": ["system": session.subjectIdentifier.system, "value": session.subjectIdentifier.value]
            ]
            body["subject"] = actor
            body["author"] = actor
            body["language"] = session.language.rawValue
            let authored = Fixture.authoredTimestamp(at: TaskClock.now())
            body["authored"] = authored
            let bytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let command = UUID()
            let accepted = try await Fixture.completeHTTP(
                assignment.task.id, session: session, bytes: bytes, bearer: bearer, command: command, on: app
            )
            try #require(accepted.status == .ok)
            let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: accepted)
            #expect(receipt.taskId == assignment.task.id && UUID(uuidString: receipt.consentId) == assignment.consent)
            #expect(receipt.sessionId == session.id && receipt.subjectIdentifier == session.subjectIdentifier)
            #expect(receipt.language == session.language && receipt.authored == authored)
            #expect(receipt.revision == assignment.task.revision && receipt.questionnaireSHA256 == assignment.task.sha256)
            #expect(receipt.responseSHA256 == FHIRValidationClient.digest(bytes))
            let retry = try await Fixture.completeHTTP(assignment.task.id, session: session, bytes: bytes, bearer: bearer, command: command, on: app)
            try #require(retry.status == .ok)
            #expect(try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: retry) == receipt)
            return (receipt, bytes)
        }

        /// Read the same retained artifact the future custody worker will consume, including its writer context.
        private static func checkRetainedHomeVitals(
            _ receipt: Components.Schemas.TaskCompletionReceipt, bytes: Data, studyID: UUID, on app: Application
        ) async throws -> Int64 {
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("""
                SELECT response_artifact_id, version FROM task_completions
                WHERE id = \(bind: try receipt.id.requireId()) AND task_id = \(bind: receipt.taskId)
                """)
                .first())
            let artifact = try #require(try await StoredArtifact.find(row.decode(column: "response_artifact_id", as: UUID.self), on: app.db))
            let study = try #require(try await Study.find(studyID, on: app.db))
            let retained = try await ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self]).download(
                id: artifact.requireID(),
                ownerID: receipt.subjectIdentifier.value.requireId(),
                purpose: .taskResponse,
                expected: (artifact.reference().key, receipt.responseSHA256),
                scope: .study(.init(studyID: studyID, groupID: study.$group.id))
            )
            #expect(retained == bytes)
            return try row.decode(column: "version", as: Int64.self)
        }

        private static func loinc(_ resource: StudyProjectionJSON) -> [String] {
            (resource["code"]?["coding"]?.array ?? []).compactMap { coding in
                coding["system"]?.string == "http://loinc.org" ? coding["code"]?.string : nil
            }
        }

        private static func checkQuantity(_ resource: StudyProjectionJSON, unit: String, value: Double) throws {
            let quantity = try #require(resource["valueQuantity"])
            #expect(quantity["system"]?.string == "http://unitsofmeasure.org" && quantity["code"]?.string == unit)
            let encodedValue = try #require(quantity["value"]).encoded()
            #expect(try JSONDecoder().decode(Double.self, from: encodedValue) == value)
        }

        private static func checkMeasurementValues(_ observations: [StudyProjectionJSON], includesWeight: Bool) throws {
            if includesWeight {
                let weight = try #require(observations.first { Self.loinc($0) == ["29463-7"] })
                #expect(weight["component"] == nil)
                try Self.checkQuantity(weight, unit: "kg", value: 72.5)
            }
            let panel = try #require(observations.first { Self.loinc($0) == ["85354-9"] })
            #expect(panel["valueQuantity"] == nil)
            let components = try #require(panel["component"]?.array)
            #expect(components.flatMap { Self.loinc($0) }.sorted() == ["8462-4", "8480-6"])
            for (code, value) in [("8462-4", 76.0), ("8480-6", 118.0)] {
                try Self.checkQuantity(#require(components.first { Self.loinc($0) == [code] }), unit: "mm[Hg]", value: value)
            }
        }

        private static func exposesTaskResponse(_ resource: StudyProjectionJSON) -> Bool {
            switch resource {
            case .object(let fields):
                if let type = fields["resourceType"]?.string, ["Task", "QuestionnaireResponse"].contains(type) {
                    return true
                }
                if fields["reference"]?.string?.split(separator: "/").contains("QuestionnaireResponse") == true {
                    return true
                }
                return fields.values.contains(where: exposesTaskResponse)
            case .array(let values):
                return values.contains(where: exposesTaskResponse)
            case .scalar:
                return false
            }
        }

        func checkArchive(_ export: FrozenTaskExportTests.Export, clinicalScope: ClinicalScope = .weightAndPressure) throws {
            let taskLine = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: assignment.task.id)
            let task = try #require(taskLine.resources.first)
            let response = try #require(taskLine.resources.dropFirst().first)
            let reference = acceptedCompletion.reference
            #expect(export.members.filter { $0.bundleId == receipt.taskId && $0.taskStatus == .completed }.map(\.versions) == [[reference]])
            #expect(task["output"]?.array?.map { $0["valueReference"]?["reference"]?.string } == [reference])
            #expect(response["id"]?.string == receipt.id.lowercased() && response["meta"]?["versionId"]?.string == String(version))
            #expect(response["language"]?.string == receipt.language.rawValue && response["authored"]?.string == receipt.authored)
            let submitted = try StudyProjectionJSON.readResult(bytes)
            // Includes the original weight answer and the two answers in the same blood-pressure group.
            let acceptedItems = try #require(submitted["item"])
            #expect(try response["item"]?.encoded() == acceptedItems.encoded())
            #expect(response["questionnaire"]?.string == submitted["questionnaire"]?.string)
            try FrozenStudyExportTests.checkPublishedQuestionnaire(in: export.data, assignment: assignment.task, task: task)
            if clinicalScope != .none {
                try checkClinicalObservations(
                    export.data, responseReference: reference, includesWeight: clinicalScope == .weightAndPressure
                )
            }
        }

        func checkMeasurementOnlyCapture(study: UUID, bearer: String, on app: Application) async throws -> FrozenTaskExportTests.Export {
            let scope = Components.Schemas.FrozenExportScope(
                tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false
            )
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer, scope: scope)
            try #require(created.status == .ok)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(try FrozenStudyExportTests.manifest(created).id)"
            let result = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            try FrozenStudyExportTests.checkArchive(result.data, manifest: result.manifest)
            #expect(result.members.count == 4 && result.members.allSatisfy { $0.kind == .record })
            try checkClinicalObservations(result.data, responseReference: nil, includesWeight: true)
            return result
        }

        private func checkClinicalObservations(_ archive: Data, responseReference: String?, includesWeight: Bool) throws {
            let entries = try TarArchiveFixture.extract(archive).entries
            func resources(of type: String) throws -> [StudyProjectionJSON] {
                try entries.filter { $0.path.hasPrefix("data/\(type)/") }.flatMap { entry in
                    try entry.bytes.split(separator: 0x0A).map { try StudyProjectionJSON.readResult(Data($0)) }
                }
            }
            let provenances = try resources(of: "Provenance").filter {
                ($0["entity"]?.array ?? []).contains { $0["what"]?["type"]?.string == "QuestionnaireResponse" }
            }
            try #require(provenances.count == 1)
            let origin = try #require(provenances.first)
            let links = (origin["entity"]?.array ?? []).compactMap { entity -> StudyProjectionJSON? in
                guard entity["what"]?["type"]?.string == "QuestionnaireResponse" else {
                    return nil
                }
                return entity["what"]
            }
            try #require(links.count == 1)
            let link = try #require(links.first)
            #expect(link["reference"]?.string == responseReference && link["identifier"] == nil)
            if responseReference == nil {
                #expect(link["display"]?.string == "Questionnaire response")
                let rows = try entries.filter { $0.path.hasPrefix("data/") && $0.path.hasSuffix(".ndjson") }.flatMap { entry in
                    try entry.bytes.split(separator: 0x0A).map { try StudyProjectionJSON.readResult(Data($0)) }
                }
                #expect(!rows.contains(where: Self.exposesTaskResponse))
            }
            let targets = try #require(origin["target"]?.array).compactMap { $0["reference"]?.string }
                .filter { $0.hasPrefix("Observation/") }
            let expectedCount = includesWeight ? 2 : 1
            try #require(targets.count == expectedCount && Set(targets).count == expectedCount)
            let observations = try resources(of: "Observation").filter { observation in
                observation["id"]?.string.map { targets.contains("Observation/\($0)") } == true
            }
            try #require(observations.count == expectedCount)
            for observation in observations {
                let dependencies = observation["derivedFrom"]?.array ?? []
                #expect(dependencies.compactMap { $0["reference"]?.string } == responseReference.map { [$0] } ?? [])
                #expect(dependencies.count == (responseReference == nil ? 0 : 1))
                #expect(observation["subject"]?["identifier"]?["system"]?.string == receipt.subjectIdentifier.system)
                #expect(observation["subject"]?["identifier"]?["value"]?.string == receipt.subjectIdentifier.value)
            }
            try Self.checkMeasurementValues(observations, includesWeight: includesWeight)
        }
    }
}
