// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import SQLKit
import Testing
@testable import TroveServer


struct TaskObservationWorkerWriterTests {
    private static func output(
        _ value: ClinicalOutputValue, end: String? = nil, source: String? = nil
    ) throws -> ValidatedExchangeEvent.Output {
        try .init(
            fullURL: "urn:uuid:ef849bb2-0938-434a-b2e9-5913bdcd1fb7",
            profile: "https://example.org/fhir/StructureDefinition/observation",
            measurementBounds: .init(sourceStart: "2026-08-28T08:32:00.123456789-07:00", sourceEnd: end),
            sourceRecordIdentifier: .init(system: "urn:test:record", value: "record"),
            sourceOutputIdentifier: .init(system: "urn:test:output", value: "output"),
            writerIdentifier: nil,
            writerVersion: nil,
            value: value,
            codeSystem: "http://loinc.org",
            code: "29463-7",
            sourceTypeIdentifier: source
        )
    }

    @Test
    func preservesExactDecimalTextAndFractionInTheSQLPointShape() throws {
        let quantity = "72.50000000000000000001"
        let output = try Self.output(.quantity(value: quantity, system: "http://unitsofmeasure.org", code: "kg"))
        let bytes = try JSONEncoder().encode(TaskObservationWorkerWriter.Point(output))
        let point = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(point.keys) == [
            "url", "profile", "identifier_system", "identifier_value", "code_system", "code", "effective_at",
            "effective_seconds", "effective_fraction", "value_kind", "quantity_value", "quantity_system", "quantity_code"
        ])
        #expect(point["quantity_value"] as? String == quantity)
        #expect(point["effective_fraction"] as? String == "123456789")
        #expect(point["effective_seconds"] as? Int64 == output.measurementBounds.start.seconds)
        #expect(point["effective_at"] as? String == "2026-08-28T15:32:00.123457Z")
    }

    @Test
    func encodesCodedAndPanelValuesWithoutSubstitutingQuantityFields() throws {
        let coded = try TaskObservationWorkerWriter.Point(Self.output(.coded(system: "urn:test:result", code: "value")))
        #expect(coded.valueKind == "coded")
        #expect(coded.valueCodeSystem == "urn:test:result" && coded.valueCode == "value")
        #expect(coded.quantityValue == nil)
        let panel = try TaskObservationWorkerWriter.Point(Self.output(.components))
        #expect(panel.valueKind == "components")
        #expect(panel.quantityValue == nil && panel.valueCode == nil)
    }

    @Test
    func refusesIntervalsAdapterEvidenceAndUnsupportedValueShapes() throws {
        let interval = try Self.output(.components, end: "2026-08-28T08:33:00-07:00")
        let native = try Self.output(.components, source: "native")
        let sampled = try Self.output(.sampledData)
        for output in [interval, native, sampled] {
            #expect(throws: ServerError.self) { try TaskObservationWorkerWriter.Point(output) }
        }
    }

    @Test
    func serializesOnlyTheSupportedTrustedAuditFieldsAndRejectsDelegation() throws {
        var context = AuditEvent.Context(actor: .init(issuer: "urn:test:issuer", subject: "worker"))
        let bytes = try JSONEncoder().encode(TaskObservationWorkerWriter.AuditInput(context))
        let audit = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(audit.keys) == ["actorIssuer", "actorSubject", "correlationId"])
        #expect(audit["actorSubject"] as? String == "worker")
        #expect((audit["correlationId"] as? String).flatMap(UUID.init(uuidString:)) == context.correlationID)
        context.delegationID = UUID()
        #expect(throws: AuditError.invalidMetadata) { try TaskObservationWorkerWriter.AuditInput(context) }
    }
}


extension TaskObservationWorkerWriterTests {
    @Test
    func serializesTheRecordContextAndCompleteValidatedOutputs() throws {
        let output = try Self.output(.components)
        var event = ValidatedExchangeEvent(
            rawBytes: Data(),
            recorded: .init(seconds: 1_700_000_000, fraction: "0123456789"),
            validatorIdentity: "test-validator",
            eventIdentifierSystem: "urn:test:event",
            eventIdentifierValue: "event",
            deploymentIdentifiers: .init(systems: [:]),
            participants: [],
            nodes: [],
            outputs: [output]
        )
        let contextURL = "urn:uuid:5ec16bec-ca6a-4177-aa4f-af5d1c44157d"
        event.questionnaireContexts = [.init(fullURL: contextURL, identifier: .init(system: "urn:test:response", value: "context"))]
        event.derivations = [.init(outputFullURL: output.fullURL, target: .local(contextURL))]
        let key = try Self.keyFixture()
        let projection = try TaskObservationWorkerWriter.Projection(event: event, outputURLs: [output.fullURL], keyContext: key)
        let bytes = try JSONEncoder().encode(projection)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(body.keys) == [
            "keyContext", "recordSystem", "recordValue", "recordedSeconds", "recordedFraction", "contextSystem", "contextValue", "points"
        ])
        #expect(body["recordedFraction"] as? String == "0123456789")
        #expect(body["contextValue"] as? String == "context")
        let points = try #require(body["points"] as? [[String: Any]])
        #expect(points.map { $0["url"] as? String } == [output.fullURL])
        #expect(throws: ServerError.self) {
            try TaskObservationWorkerWriter.Projection(event: event, outputURLs: [], keyContext: key)
        }
        event.derivations = [.init(outputFullURL: output.fullURL, target: .local(output.fullURL))]
        #expect(throws: ServerError.self) {
            try TaskObservationWorkerWriter.Projection(event: event, outputURLs: [output.fullURL], keyContext: key)
        }
    }
}


extension TaskObservationWorkerWriterTests {
    private struct Acknowledgement: SQLRow {
        let eventID: UUID
        let receivedAt: Date?

        var allColumns: [String] { ["event_id", "received_at"] }

        func contains(column: String) -> Bool { allColumns.contains(column) }

        func decodeNil(column: String) throws -> Bool {
            !contains(column: column) || (column == "received_at" && receivedAt == nil)
        }

        func decode<D: Decodable>(column: String, as type: D.Type) throws -> D {
            let value: D? = switch column {
            case "event_id": eventID as? D
            case "received_at": receivedAt as? D
            default: nil
            }
            guard let value else { throw ServerError.unexpectedError }
            return value
        }
    }

    private static func keyFixture() throws -> SourceIdentityKeyContext {
        let root = "https://example.org/fhir"
        return try .init(
            owner: (UUID(), UUID()),
            keyID: UUID(),
            epoch: KeyEpoch(1),
            identifierRoot: root,
            repository: BusinessIdentifier(system: IdentifierSystem(root + "/repository"), value: "questionnaire-response")
        )
    }

    @Test
    func encodesOnlyTheFivePreparedKeyContextFields() throws {
        let key = try Self.keyFixture()
        let data = try JSONEncoder().encode(TaskObservationWorkerWriter.KeyContext(key))
        let context = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(Set(context.keys) == ["keyId", "epoch", "identifierRoot", "repositorySystem", "repositoryValue"])
        #expect(context["keyId"].flatMap(UUID.init(uuidString:)) == key.keyID)
        #expect(context["epoch"] == key.epoch.rawValue)
        #expect(context["identifierRoot"] == key.identifierRoot)
        #expect(context["repositorySystem"] == key.repository.system.rawValue)
        #expect(context["repositoryValue"] == key.repository.value)
    }

    @Test
    func acceptsOnlyOneMatchingStoredAcknowledgement() throws {
        let id = UUID()
        let receivedAt = Date(timeIntervalSinceReferenceDate: 700_000_000.123456)
        let row = Acknowledgement(eventID: id, receivedAt: receivedAt)
        #expect(try TaskObservationWorkerWriter.acknowledgement([row], expectedEventID: id)
            == .committed(eventID: id, receivedAt: receivedAt))
        let invalid = [
            [], [row, row], [Acknowledgement(eventID: UUID(), receivedAt: receivedAt)],
            [Acknowledgement(eventID: id, receivedAt: nil)]
        ]
        for rows in invalid {
            #expect(throws: ServerError.self) {
                try TaskObservationWorkerWriter.acknowledgement(rows, expectedEventID: id)
            }
        }
    }
}
