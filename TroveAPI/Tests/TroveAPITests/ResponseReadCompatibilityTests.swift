// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes


struct ResponseReadCompatibilityTests {
    @Test
    func validationDiagnosticIgnoresAnAddedFieldButStillRequiresItsMessage() throws {
        let diagnostic = Data("""
            {
                "severity": "warning", "source": "grove", "rule": "example-warning",
                "path": "Questionnaire.item[0]", "message": "Review the example",
                "guidance": {"heading": "Details"}
            }
            """.utf8)
        let decoded = try JSONDecoder().decode(Components.Schemas.ValidationDiagnostic.self, from: diagnostic)
        #expect(decoded.message == "Review the example")

        let incomplete = Data("""
            {"severity": "warning", "source": "grove", "rule": "example-warning", "path": ""}
            """.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Components.Schemas.ValidationDiagnostic.self, from: incomplete)
        }
    }

    @Test
    func taskFailureReceiptKeepsItsOutcomeWithAnAddedField() throws {
        let receipt = Data("""
            {
                "id": "ba3131d0-b338-432a-9b79-4baf94250db9",
                "taskId": "\(String(repeating: "a", count: 64))",
                "sessionId": "da18eb33-de79-461c-a021-950e07836cd7",
                "version": 2,
                "failedAt": "2026-12-12T00:00:00Z",
                "acknowledgement": {"accepted": true}
            }
            """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persisted = try decoder.decode(Components.Schemas.TaskFailureReceipt.self, from: receipt)
        let outcome = try decoder.decode(Components.Schemas.TaskOutcomeReceipt.self, from: receipt)
        #expect(outcome == .TaskFailureReceipt(persisted))
        #expect(persisted.version == 2)
    }

    @Test
    func receiptWithBothOutcomeSignaturesIsRejected() throws {
        let receipt = Data("""
            {
                "id": "ba3131d0-b338-432a-9b79-4baf94250db9",
                "taskId": "\(String(repeating: "a", count: 64))",
                "sessionId": "da18eb33-de79-461c-a021-950e07836cd7",
                "version": 2, "failedAt": "2026-12-12T00:00:00Z",
                "consentId": "7743f25a-9aff-4840-b7e3-4e26087043f3", "revision": 2,
                "questionnaireSHA256": "\(String(repeating: "b", count: 64))",
                "responseSHA256": "\(String(repeating: "c", count: 64))",
                "language": "de", "authored": "2026-12-12T00:00:00Z", "acceptedAt": "2026-12-12T00:00:00Z",
                "performanceWindow": {"start": "2026-12-12T00:00:00Z"},
                "subjectIdentifier": {"system": "https://example.test/subjects", "value": "study-subject"}
            }
            """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        _ = try decoder.decode(Components.Schemas.TaskCompletionReceipt.self, from: receipt)
        _ = try decoder.decode(Components.Schemas.TaskFailureReceipt.self, from: receipt)
        #expect(throws: DecodingError.self) {
            try decoder.decode(Components.Schemas.TaskOutcomeReceipt.self, from: receipt)
        }
    }

    @Test
    func studyPatchStillRefusesAnUnknownField() {
        let request = Data(#"{"unknownPatchField": true}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Components.Schemas.StudyPatchInput.self, from: request)
        }
    }
}
