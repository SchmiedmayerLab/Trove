//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient


struct PendingConsentOutboxTests {
    private let scope = DeliveryScope(backend: "https://trove.example.test", issuer: "https://id.example.test", subject: "synthetic")

    @Test
    func exactSignedCommandSurvivesReopenAndWrongAuthorityCannotReadOrClearIt() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("delivery.sqlite")
        let original = command()
        let enrollment = original.evidence.enrollmentID
        let initial = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew)
        try await initial.stageConsent(original, expectedScope: scope)
        await initial.close()

        let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let wrongScopes = [
            DeliveryScope(backend: "https://other.example.test", issuer: scope.issuer, subject: scope.subject),
            DeliveryScope(backend: scope.backend, issuer: "https://other.example.test", subject: scope.subject),
            DeliveryScope(backend: scope.backend, issuer: scope.issuer, subject: "different")
        ]
        for wrong in wrongScopes {
            #expect(throws: DeliveryJournalError.wrongScope) {
                try EventDeliveryJournal(url: url, scope: wrong, mode: .openExisting)
            }
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await reopened.pendingConsent(for: enrollment, expectedScope: wrong)
            }
            await #expect(throws: DeliveryJournalError.wrongScope) {
                try await reopened.clearPendingConsent(enrollment: enrollment, commandID: original.evidence.commandID, expectedScope: wrong)
            }
        }
        #expect(try await reopened.pendingConsent(for: UUID(), expectedScope: scope) == nil)
        await #expect(throws: DeliveryJournalError.receiptConflict) {
            try await reopened.stageConsent(command(enrollment: enrollment), expectedScope: scope)
        }
        try await reopened.clearPendingConsent(enrollment: enrollment, commandID: UUID(), expectedScope: scope)
        #expect(try await reopened.pendingConsent(for: enrollment, expectedScope: scope) == original)
        try await reopened.clearPendingConsent(enrollment: enrollment, commandID: original.evidence.commandID, expectedScope: scope)
        #expect(try await reopened.pendingConsent(for: enrollment, expectedScope: scope) == nil)
        await reopened.close()
    }

    @Test
    func exceedingTheSharedByteBudgetLeavesNoPartialCommand() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("delivery.sqlite")
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew, limits: .init(maximumBytes: 2_048))
        let long = command(pdf: Data(repeating: 5, count: 2_048))
        await #expect(throws: DeliveryJournalError.capacityExceeded) {
            try await journal.stageConsent(long, expectedScope: scope)
        }
        #expect(try await journal.pendingConsentIdentity(for: long.evidence.enrollmentID, expectedScope: scope) == nil)
        let valid = command(enrollment: long.evidence.enrollmentID)
        try await journal.stageConsent(valid, expectedScope: scope)
        #expect(try await journal.pendingConsent(for: valid.evidence.enrollmentID, expectedScope: scope) == valid)
        await journal.close()
    }

    /// The drawings consist of slashes, which the encoder escapes, so they take the most space a signature can.
    @Test
    func largestSignaturesAndDocumentAreRetained() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("delivery.sqlite")
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew)
        let signature = Components.Schemas.SignatureData(
            name: .init(givenName: "Test", familyName: "Participant"),
            signature: String(repeating: "/", count: PendingConsentCommand.maximumSignatureLength),
            size: [200, 100]
        )
        let signatures = Dictionary(uniqueKeysWithValues: (1...PendingConsentCommand.maximumSignatures).map { ("signature-\($0)", signature) })
        let largest = command(
            pdf: Data(repeating: 5, count: PendingConsentCommand.maximumPDFBytes),
            responses: .init(signatures: .init(additionalProperties: signatures))
        )
        try await journal.stageConsent(largest, expectedScope: scope)
        let retained = try await journal.pendingConsent(for: largest.evidence.enrollmentID, expectedScope: scope)
        let isRetained = retained == largest
        #expect(isRetained)
        await journal.close()
    }

    private func command(
        enrollment: UUID = UUID(),
        pdf: Data = Data([0, 255, 82, 10]),
        responses: Components.Schemas.UserResponses = .init(selects: .init(additionalProperties: ["language": "Deutsch"]))
    ) -> PendingConsentCommand {
        .init(evidence: .init(
            enrollmentID: enrollment,
            commandID: UUID(),
            studyID: UUID(),
            studyTitle: "Synthetic study",
            reviewedRevision: 2,
            reviewedBundleSHA256: String(repeating: "a", count: 64),
            clientCapabilities: .init(definitionSchemaVersions: ["schema"], executionCapabilities: ["first", "second"]),
            presentation: .init(presentationId: UUID().uuidString, locale: "de-DE", digest: String(repeating: "b", count: 64)),
            enrollmentETag: "\"enrollment-\(enrollment.uuidString)-v1\"",
            expectedEnrollmentVersion: 1,
            responses: responses
        ), pdf: pdf)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
}
