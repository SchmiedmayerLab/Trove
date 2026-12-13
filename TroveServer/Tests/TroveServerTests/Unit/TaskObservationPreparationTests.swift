// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import GroveFHIRContract
import ModelsR4
import Testing
import TroveAPITypes
@testable import TroveServer


struct TaskObservationPreparationTests {
    private struct Fixture {
        let questionnaire: Data
        let response: Data
        let evidence: TaskObservationDerivationStore.Evidence
        let producer: TaskObservationPreparation.Producer

        init(
            editQuestionnaire: ((inout [String: Any]) throws -> Void)? = nil,
            editResponse: (inout [String: Any]) throws -> Void = { _ in }
        ) throws {
            questionnaire = try Self.instrument(editQuestionnaire)
            let scope = TaskObservationDerivationStore.Scope(participantID: UUID(), enrollmentID: UUID(), studyID: UUID(), groupID: UUID())
            let subject = try StudyDataIdentifiers(studyID: scope.studyID).subject(enrollmentID: scope.enrollmentID)
            let subjectEvidence = Components.Schemas.TaskSubjectIdentifier(system: subject.system.rawValue, value: subject.value)
            var body = try #require(JSONSerialization.jsonObject(with: Self.bytes("questionnaire-response")) as? [String: Any])
            let patient: [String: Any] = ["type": "Patient", "identifier": ["system": subject.system.rawValue, "value": subject.value]]
            body["subject"] = patient
            body["author"] = patient
            try editResponse(&body)
            let authored = try #require(body["authored"] as? String)
            let authoredAt = try Date.ISO8601FormatStyle().parse(authored)
            response = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let instrument = PublishedStudyService.TaskInstrument(
                studyID: scope.studyID,
                publicationID: UUID(),
                revision: 1,
                artifactID: UUID(),
                componentID: UUID(),
                baseLanguage: "en-US",
                sha256: FHIRValidationClient.digest(questionnaire)
            )
            let admission = TaskAdmission(
                instrument: instrument,
                subjectIdentifier: subjectEvidence,
                window: .init(start: authoredAt.addingTimeInterval(-60)),
                assignmentVersion: 1,
                consentID: UUID(),
                language: try #require(LanguageTag(rawValue: "en-US")),
                approvalID: UUID(),
                startedAt: authoredAt
            )
            let id = UUID()
            let receipt = Components.Schemas.TaskCompletionReceipt(
                id: id.uuidString.lowercased(),
                taskId: "synthetic-task",
                sessionId: UUID().uuidString.lowercased(),
                consentId: admission.consentID.uuidString.lowercased(),
                revision: instrument.revision,
                questionnaireSHA256: instrument.sha256,
                responseSHA256: FHIRValidationClient.digest(response),
                language: admission.language,
                authored: authored,
                acceptedAt: authoredAt.addingTimeInterval(60),
                performanceWindow: admission.window,
                subjectIdentifier: subjectEvidence
            )
            evidence = .init(scope: scope, completionID: id, version: 2, receipt: receipt, admission: admission, responseArtifactID: UUID())
            producer = try Self.makeProducer(subject: subject)
        }

        private static func makeProducer(subject: BusinessIdentifier) throws -> TaskObservationPreparation.Producer {
            let identity = try OpaqueIdentityScope(
                root: IdentifierSystem("https://test.example.org/fhir"),
                keyID: "test-key",
                epoch: KeyEpoch(1),
                key: SymmetricKey(data: Data(repeating: 1, count: 32))
            )
            let exchange = try ExchangeProducer(
                identityScope: identity,
                subject: .logical(subject),
                application: .init(name: "Worker Test", bundleIdentifier: "org.example.test", version: "1"),
                host: .init(operatingSystemVersion: "1")
            )
            return .init(
                exchange: exchange,
                identity: identity,
                repository: try BusinessIdentifier(system: "https://test.example.org/fhir/repository", value: "questionnaire-response")
            )
        }

        private static func bytes(_ name: String) throws -> Data {
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "HomeVitals"))
            return try Data(contentsOf: url)
        }

        private static func instrument(_ edit: ((inout [String: Any]) throws -> Void)?) throws -> Data {
            let bytes = try Self.bytes("questionnaire")
            guard let edit else {
                return bytes
            }
            var questionnaire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            try edit(&questionnaire)
            return try JSONSerialization.data(withJSONObject: questionnaire, options: [.sortedKeys])
        }
    }

    private actor ValidatorDouble {
        var submissions: [Data] = []

        func receive(_ purpose: FHIRValidationClient.Purpose, _ bytes: Data, wrongDigest: Bool, wrongPurpose: Bool = false) throws -> (Int, Data) {
            #expect(purpose == .taskObservationExchange)
            submissions.append(bytes)
            let reply: [String: Any] = [
                "valid": true,
                "sha256": wrongDigest ? String(repeating: "0", count: 64) : FHIRValidationClient.digest(bytes),
                "contractRevision": FHIRValidationClient.contractRevision,
                "validatorIdentity": QuestionnaireWorkerReply.identity,
                "purpose": wrongPurpose ? FHIRValidationClient.Purpose.event.rawValue : purpose.rawValue
            ]
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
    }

    private static func validationFrame(questionnaire: Data, exchange: Data) -> Data {
        let segments = [
            Data(#"{"resourceType":"Bundle","type":"collection","entry":[{"resource":"#.utf8),
            questionnaire, Data(#"},{"resource":"#.utf8), exchange, Data("}]}".utf8)
        ]
        return segments.reduce(into: Data()) { $0.append($1) }
    }

    @Test
    func validatesTheExactGeneratedRecordAndPreservesReceiptRetryBytes() async throws {
        let fixture = try Fixture()
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: false)
        })
        var outputs: [Data] = []
        for _ in 0..<2 {
            let event = try await TaskObservationPreparation.validateRecord(
                fixture.evidence, pair: (fixture.questionnaire, fixture.response), producer: fixture.producer, validator: validator
            )
            #expect(event.record.outputFullURLs.count == 2)
            #expect(event.validatorIdentity == QuestionnaireWorkerReply.identity)
            #expect(throws: ServerError.self) {
                try FHIRPointProjection.project(validatedBytes: event.record.json, validatorIdentity: event.validatorIdentity)
            }
            outputs.append(event.record.json)
        }
        #expect(outputs[0] == outputs[1])
        #expect(await transport.submissions == outputs.map { Self.validationFrame(questionnaire: fixture.questionnaire, exchange: $0) })
        try Self.checkHomeVitals(outputs[0], acceptedAt: fixture.evidence.receipt.acceptedAt)
    }
}


extension TaskObservationPreparationTests {
    private static func addHeight(to instrument: inout [String: Any]) throws {
        var items = try #require(instrument["item"] as? [[String: Any]])
        var height = try #require(items.first { $0["linkId"] as? String == "body-weight" })
        height["linkId"] = "body-height"
        height["text"] = "Body height"
        height["code"] = [["system": "http://loinc.org", "code": "8302-2"]]
        var extensions = try #require(height["extension"] as? [[String: Any]])
        let units = try #require(extensions.firstIndex {
            $0["url"] as? String == "http://hl7.org/fhir/StructureDefinition/questionnaire-unitOption"
        })
        extensions[units]["valueCoding"] = ["system": "http://unitsofmeasure.org", "code": "cm", "display": "cm"]
        height["extension"] = extensions
        items.append(height)
        instrument["item"] = items
    }

    private static func answerHeight(in response: inout [String: Any]) {
        let quantity: [String: Any] = ["value": 172, "system": "http://unitsofmeasure.org", "code": "cm", "unit": "cm"]
        response["item"] = [["linkId": "body-height", "answer": [["valueQuantity": quantity]]]]
    }

    @Test
    func preparesBodyHeightWithOtherDeclaredMeasurementsUnanswered() async throws {
        let fixture = try Fixture(editQuestionnaire: Self.addHeight, editResponse: Self.answerHeight)
        let canonical = try #require(Profile.groveMobileBodyHeight.value?.url.absoluteString)
        let height = try #require(CollectionObservationProfile(rawValue: canonical))
        #expect(TaskQuestionnaireExtraction.isSupported(fixture.questionnaire))
        #expect(TaskQuestionnaireExtraction.declaredProfiles(in: fixture.questionnaire) == [.bodyWeight, .bloodPressure, height])
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: false)
        })
        let checked = try await TaskObservationPreparation.validateRecord(
            fixture.evidence, pair: (fixture.questionnaire, fixture.response), producer: fixture.producer, validator: validator
        )
        #expect(await transport.submissions == [Self.validationFrame(questionnaire: fixture.questionnaire, exchange: checked.record.json)])
        let graph = try ExchangeGraph(validating: checked.record.json, kind: .active)
        let (nodes, resources) = try FHIRPointProjection.index(graph.bundle.entry ?? [])
        let output = try #require(nodes.first { $0.resourceType == "Observation" })
        #expect(checked.record.outputFullURLs == [output.fullURL])
        let observation = try #require(resources[output.fullURL]?.get(if: Observation.self))
        let quantities = try ValidatedQuantityLexemes.extract(from: checked.record.json)
        let point = try FHIRObservationValueProjection(observation: observation, quantityText: quantities[output.ordinal])
        #expect(point.codeSystem == "http://loinc.org")
        #expect(point.code == "8302-2")
        #expect(point.value == .quantity(value: "172", system: "http://unitsofmeasure.org", code: "cm"))
        let subject = try #require(checked.record.subject)
        let homeVitals = try Fixture()
        let originalProfiles = TaskQuestionnaireExtraction.declaredProfiles(in: homeVitals.questionnaire)
        #expect(throws: ServerError.self) {
            try TaskObservationPreparation.checkEvent(
                checked.record,
                subject: subject,
                systems: fixture.producer.identity.systems,
                profiles: originalProfiles
            )
        }
    }
}


extension TaskObservationPreparationTests {
    @Test(arguments: ["undeclared", "requires-secondary-coding", "repeating"])
    func workerRechecksAdmissionEligibilityBeforeValidation(scenario: String) async throws {
        let fixture = try Fixture(editQuestionnaire: { instrument in
            var items = try #require(instrument["item"] as? [[String: Any]])
            switch scenario {
            case "undeclared":
                items = items.map { item in
                    var plain = item
                    plain["extension"] = (plain["extension"] as? [[String: Any]])?.filter {
                        $0["url"] as? String != "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-observationExtract"
                    }
                    return plain
                }
            case "requires-secondary-coding":
                items[0]["code"] = [["system": "http://loinc.org", "code": "40443-4"]]
            default:
                items[0]["repeats"] = true
            }
            instrument["item"] = items
        })
        #expect(!TaskQuestionnaireExtraction.isSupported(fixture.questionnaire))
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: false)
        })
        await #expect(throws: ServerError.self) {
            try await TaskObservationPreparation.validateRecord(
                fixture.evidence, pair: (fixture.questionnaire, fixture.response), producer: fixture.producer, validator: validator
            )
        }
        #expect(await transport.submissions.isEmpty)
    }
}


extension TaskObservationPreparationTests {
    @Test(arguments: ["author", "writer"])
    func rejectsOtherAttributionEvenWithMatchingDigest(field: String) async throws {
        let fixture = try Fixture()
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: false)
        })
        var body = try #require(JSONSerialization.jsonObject(with: fixture.response) as? [String: Any])
        switch field {
        case "author":
            body["author"] = ["type": "Patient", "identifier": ["system": fixture.evidence.receipt.subjectIdentifier.system, "value": "other"]]
        default:
            var extensions = try #require(body["extension"] as? [[String: Any]])
            let writer = try #require(extensions.firstIndex { $0["url"] as? String == TaskResponseAttribution.writerContextURL })
            extensions[writer]["extension"] = [["url": "unverified", "valueString": "synthetic"]]
            body["extension"] = extensions
        }
        let response = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let original = fixture.evidence
        var receipt = original.receipt
        receipt.responseSHA256 = FHIRValidationClient.digest(response)
        let evidence = TaskObservationDerivationStore.Evidence(
            scope: original.scope,
            completionID: original.completionID,
            version: original.version,
            receipt: receipt,
            admission: original.admission,
            responseArtifactID: original.responseArtifactID
        )
        await #expect(throws: ServerError.self) {
            try await TaskObservationPreparation.validateRecord(
                evidence, pair: (fixture.questionnaire, response), producer: fixture.producer, validator: validator
            )
        }
        #expect(await transport.submissions.isEmpty)
    }
}


extension TaskObservationPreparationTests {
    private static func checkHomeVitals(_ bytes: Data, acceptedAt: Date) throws {
        let bundle = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let entries = try #require(bundle["entry"] as? [[String: Any]])
        let resources = entries.compactMap { $0["resource"] as? [String: Any] }
        let provenance = try #require(resources.first { $0["resourceType"] as? String == "Provenance" })
        let recorded = try #require(provenance["recorded"] as? String)
        #expect(try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(recorded) == acceptedAt)
        let observations = resources.filter { $0["resourceType"] as? String == "Observation" }
        try #require(observations.count == 2)
        let weight = try #require(observations.first { coding($0) == "29463-7" })
        let quantity = try #require(weight["valueQuantity"] as? [String: Any])
        #expect(quantity["value"] as? Double == 72.5)
        #expect(quantity["system"] as? String == "http://unitsofmeasure.org")
        #expect(quantity["code"] as? String == "kg")
        let pressure = try #require(observations.first { coding($0) == "85354-9" })
        let components = try #require(pressure["component"] as? [[String: Any]])
        #expect(components.count == 2)
        #expect(Set(components.compactMap(coding)) == ["8480-6", "8462-4"])
        for component in components {
            let result = try #require(component["valueQuantity"] as? [String: Any])
            #expect(result["system"] as? String == "http://unitsofmeasure.org")
            #expect(result["code"] as? String == "mm[Hg]")
        }
    }

    private static func coding(_ resource: [String: Any]) -> String? {
        let code = resource["code"] as? [String: Any]
        return (code?["coding"] as? [[String: Any]])?.first?["code"] as? String
    }
}


extension TaskObservationPreparationTests {
    @Test(arguments: [true, false])
    func refusesEitherInputWithDifferentBytes(questionnaire: Bool) async throws {
        let fixture = try Fixture()
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: false)
        })
        var pair = (questionnaire: fixture.questionnaire, response: fixture.response)
        if questionnaire {
            pair.questionnaire.append(0x20)
        } else {
            pair.response.append(0x20)
        }
        await #expect(throws: ServerError.self) {
            try await TaskObservationPreparation.validateRecord(fixture.evidence, pair: pair, producer: fixture.producer, validator: validator)
        }
        #expect(await transport.submissions.isEmpty)
    }

    @Test(arguments: [true, false])
    func refusesAValidatorReplyForDifferentBytesOrPurpose(wrongDigest: Bool) async throws {
        let fixture = try Fixture()
        let transport = ValidatorDouble()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try await transport.receive(purpose, bytes, wrongDigest: wrongDigest, wrongPurpose: !wrongDigest)
        })
        await #expect(throws: ServerError.self) {
            try await TaskObservationPreparation.validateRecord(
                fixture.evidence, pair: (fixture.questionnaire, fixture.response), producer: fixture.producer, validator: validator
            )
        }
        #expect(await transport.submissions.count == 1)
    }
}
