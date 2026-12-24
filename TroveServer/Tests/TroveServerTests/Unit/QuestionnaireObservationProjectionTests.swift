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
import GroveQuestionnaireExtraction
import ModelsR4
import Testing
@testable import TroveServer


@Suite
struct QuestionnaireObservationProjectionTests {
    private static let conversionInstant = Date(timeIntervalSince1970: 1_787_931_125)
    private static let defaultReceiptID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    private static let loinc = "http://loinc.org"
    private static let ucum = "http://unitsofmeasure.org"
    private static let patientReference = #""reference": "Patient/GroveQuestionnairePatientExample""#

    private static func expectTrustedPerformers(in graph: ExchangeGraph) throws {
        let bundle = try JSONDecoder().decode(ModelsR4.Bundle.self, from: graph.json)
        let entries = try #require(bundle.entry)
        let patients = entries.filter { $0.resource?.get(if: Patient.self) != nil }
        try #require(patients.count == 1)
        let entry = patients[0]
        let patient = try #require(entry.resource?.get(if: Patient.self))
        let address = try #require(entry.fullUrl?.value?.url.absoluteString)
        let identifier = try #require(patient.identifier?.first)
        #expect(try BusinessIdentifier(identifier) == Self.pseudonym())

        let observations = entries.compactMap { $0.resource?.get(if: Observation.self) }
        try #require(observations.count == 2)
        for observation in observations {
            let performers = try #require(observation.performer)
            try #require(performers.count == 1)
            #expect(performers[0].reference?.value?.string == address)
            #expect(performers[0].identifier == nil)
            #expect(observation.subject?.reference?.value?.string == address)
        }
    }

    private static func expectComponent(_ components: [ObservationComponent], code: String, value: Decimal) throws {
        let component = try #require(components.first { $0.code.coding?.first?.code?.value?.string == code })
        #expect(component.code.coding?.first?.system?.value?.url.absoluteString == loinc)
        guard case .quantity(let quantity) = component.value else {
            Issue.record("Blood pressure component must carry a quantity")
            return
        }
        expectQuantity(quantity, code: "mm[Hg]", value: value)
    }

    private static func expectQuantity(_ quantity: Quantity, code: String, value: Decimal) {
        #expect(quantity.system?.value?.url.absoluteString == ucum)
        #expect(quantity.code?.value?.string == code)
        #expect(quantity.value?.value?.decimal == value)
    }

    // The resources are copied verbatim from questionnaire/fixtures/extraction at grove-fhir aa185b756bc7.
    private static func fixture(_ name: String) throws -> Data {
        let url = try #require(Foundation.Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "HomeVitals"))
        return try Data(contentsOf: url)
    }

    private static func changedResponse(replacing original: String, with replacement: String) throws -> Data {
        let text = try String(decoding: fixture("questionnaire-response"), as: UTF8.self)
        try #require(text.contains(original))
        return Data(text.replacingOccurrences(of: original, with: replacement).utf8)
    }

    private static func pseudonym() throws -> BusinessIdentifier {
        try BusinessIdentifier(system: "https://example.org/research/participant-id", value: "participant-001")
    }

    private static func producer(subject: Subject) throws -> ExchangeProducer {
        try ExchangeProducer(
            identityScope: OpaqueIdentityScope(
                root: IdentifierSystem("https://study.example.org/fhir"),
                keyID: "test-key",
                epoch: KeyEpoch(1),
                key: SymmetricKey(data: Data(repeating: 0xA5, count: 32))
            ),
            subject: subject,
            application: ApplicationDevice(
                name: "Grove Example App", bundleIdentifier: "org.grovealliance.example.app", version: "2.0.0"
            ),
            host: HostDevice(operatingSystemVersion: "26.0", productType: "iPhone17,1")
        )
    }

    private static func project(
        response: Data,
        acceptedReceiptID: UUID = defaultReceiptID,
        subject: Subject? = nil,
        producer: ExchangeProducer? = nil
    ) async throws -> (record: ExchangeRecord, bundle: ExchangeGraph) {
        let pseudonym = try pseudonym()
        var patient = Patient(identifier: [pseudonym.fhirIdentifier])
        patient.id = "GroveQuestionnairePatientExample"
        let subject = subject ?? .bundled(pseudonym, patient)
        return try await QuestionnaireObservationProjection.project(
            questionnaire: fixture("questionnaire"),
            response: response,
            acceptedReceiptID: acceptedReceiptID,
            context: .init(
                producer: producer ?? Self.producer(subject: subject),
                subject: subject,
                repositoryScope: BusinessIdentifier(
                    system: "https://study.example.org/fhir/NamingSystem/questionnaire-response", value: "default"
                ),
                conversionInstant: conversionInstant
            )
        )
    }

    @Test
    func projectsAndPacksHomeVitalsDeterministically() async throws {
        let projected = try await Self.project(response: Self.fixture("questionnaire-response"))
        let repeated = try await Self.project(response: Self.fixture("questionnaire-response"))
        #expect(projected.record.json == repeated.record.json)
        #expect(projected.bundle.json == repeated.bundle.json)

        let records = try projected.bundle.records()
        #expect(records.count == 1)
        #expect(records.first?.version == projected.record.version)
        #expect(records.first?.outputFullURLs == projected.record.outputFullURLs)
        try Self.expectTrustedPerformers(in: projected.bundle)

        let bundle = try JSONDecoder().decode(ModelsR4.Bundle.self, from: projected.bundle.json)
        let observations = try #require(bundle.entry).compactMap { $0.resource?.get(if: Observation.self) }
        #expect(observations.count == 2)

        let weight = try #require(observations.first { $0.code.coding?.first?.code?.value?.string == "29463-7" })
        #expect(weight.code.coding?.first?.system?.value?.url.absoluteString == Self.loinc)
        #expect(weight.meta?.profile?.map { $0.value?.url.absoluteString } == [
            "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-body-weight"
        ])
        #expect(weight.component == nil)
        guard case .quantity(let weightValue) = weight.value else {
            Issue.record("Body weight must carry a standalone quantity")
            return
        }
        Self.expectQuantity(weightValue, code: "kg", value: 72.5)

        let pressure = try #require(observations.first { $0.code.coding?.first?.code?.value?.string == "85354-9" })
        #expect(pressure.code.coding?.first?.system?.value?.url.absoluteString == Self.loinc)
        #expect(pressure.meta?.profile?.map { $0.value?.url.absoluteString } == [
            "https://grovealliance.org/fhir/mobile/StructureDefinition/grove-mobile-blood-pressure"
        ])
        #expect(pressure.value == nil)
        let components = try #require(pressure.component)
        #expect(components.count == 2)
        try Self.expectComponent(components, code: "8480-6", value: 118)
        try Self.expectComponent(components, code: "8462-4", value: 76)
    }

    @Test
    func receiptIdentitySeparatesSubmissionsWithTheSameResponseIdentifier() async throws {
        let response = try Self.fixture("questionnaire-response")
        let submission = try JSONDecoder().decode(QuestionnaireResponse.self, from: response)
        let secondReceiptID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let first = try await Self.project(response: response, acceptedReceiptID: Self.defaultReceiptID)
        let second = try await Self.project(response: response, acceptedReceiptID: secondReceiptID)
        let retry = try await Self.project(response: response, acceptedReceiptID: Self.defaultReceiptID)

        #expect(first.record.sourceRecord.system == second.record.sourceRecord.system)
        #expect(first.record.sourceRecord != second.record.sourceRecord)
        #expect(first.record.version != second.record.version)
        #expect(first.record.outputFullURLs.count == 2)
        #expect(second.record.outputFullURLs.count == 2)
        #expect(Set(first.record.outputFullURLs).isDisjoint(with: second.record.outputFullURLs))
        #expect(first.record == retry.record)
        #expect(first.record.json == retry.record.json)
        #expect(first.bundle.json == retry.bundle.json)

        for packed in [first.bundle, second.bundle] {
            let bundle = try JSONDecoder().decode(ModelsR4.Bundle.self, from: packed.json)
            let responses = try #require(bundle.entry).compactMap { $0.resource?.get(if: QuestionnaireResponse.self) }
            try #require(responses.count == 1)
            #expect(responses[0].identifier == submission.identifier)
            try Self.expectTrustedPerformers(in: packed)
        }
        #expect(response == (try Self.fixture("questionnaire-response")))
    }

    @Test
    func acceptsReceiptShapedLogicalPatientReference() async throws {
        let response = try Self.changedResponse(
            replacing: Self.patientReference,
            with: #""type": "Patient", "identifier": {"system": "https://example.org/research/participant-id", "value": "participant-001"}"#
        )
        let subject = Subject.logical(try Self.pseudonym())
        let projected = try await Self.project(response: response, subject: subject)
        #expect(projected.record.subject == subject.identifier)
        #expect(projected.record.outputFullURLs.count == 2)
        try Self.expectTrustedPerformers(in: projected.bundle)
    }

    @Test
    func rejectsWrongQuestionnaireVersion() async throws {
        let response = try Self.changedResponse(replacing: "GroveHomeVitalsExample|0.10.0", with: "GroveHomeVitalsExample|0.0.0")
        await #expect(throws: QuestionnaireObservationProjection.Failure.questionnaireVersionMismatch) {
            try await Self.project(response: response)
        }
    }

    @Test
    func rejectsWrongPatientEvenWhenAuthorAgrees() async throws {
        let response = try Self.changedResponse(replacing: "Patient/GroveQuestionnairePatientExample", with: "Patient/other-patient")
        await #expect(throws: QuestionnaireObservationProjection.Failure.subjectMismatch) {
            try await Self.project(response: response)
        }
    }

    @Test
    func rejectsAnotherProducerSubject() async throws {
        let other = Subject.logical(try BusinessIdentifier(system: Self.pseudonym().system, value: "participant-002"))
        let producer = try Self.producer(subject: other)
        await #expect(throws: QuestionnaireObservationProjection.Failure.subjectMismatch) {
            try await Self.project(response: Self.fixture("questionnaire-response"), producer: producer)
        }
    }

    @Test
    func propagatesGrovesActorRefusal() async throws {
        let response = try Self.changedResponse(
            replacing: #""author": {"#,
            with: #""source": {"reference": "Patient/other-patient"}, "author": {"#
        )
        await #expect(throws: ObservationExtractionError.sourceIsNotTheSubject) {
            try await Self.project(response: response)
        }
    }

    @Test
    func propagatesGrovesUnitRefusal() async throws {
        let response = try Self.changedResponse(replacing: #""kg""#, with: #""g""#)
        await #expect(throws: ObservationExtractionError.unitMismatch(linkID: "body-weight", expected: "kg", answered: "g")) {
            try await Self.project(response: response)
        }
    }
}
