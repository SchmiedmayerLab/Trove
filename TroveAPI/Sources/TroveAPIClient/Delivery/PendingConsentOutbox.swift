//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import TroveAPITypes


/// A signed submission awaiting a definitive response. Authentication is supplied at delivery time.
public struct PendingConsentCommand: Equatable, Sendable {
    public struct Evidence: Codable, Equatable, Sendable {
        public let enrollmentID: UUID
        public let commandID: UUID
        public let studyID: UUID
        public let studyTitle: String
        public let reviewedRevision: Int
        public let reviewedBundleSHA256: String?
        public let clientCapabilities: Components.Schemas.ClientCapabilities
        public let presentation: Components.Schemas.ConsentPresentationReference
        public let enrollmentETag: String
        public let expectedEnrollmentVersion: Int64
        public let responses: Components.Schemas.UserResponses

        public init(
            enrollmentID: UUID,
            commandID: UUID,
            studyID: UUID,
            studyTitle: String,
            reviewedRevision: Int,
            reviewedBundleSHA256: String?,
            clientCapabilities: Components.Schemas.ClientCapabilities,
            presentation: Components.Schemas.ConsentPresentationReference,
            enrollmentETag: String,
            expectedEnrollmentVersion: Int64,
            responses: Components.Schemas.UserResponses
        ) {
            self.enrollmentID = enrollmentID
            self.commandID = commandID
            self.studyID = studyID
            self.studyTitle = studyTitle
            self.reviewedRevision = reviewedRevision
            self.reviewedBundleSHA256 = reviewedBundleSHA256
            self.clientCapabilities = clientCapabilities
            self.presentation = presentation
            self.enrollmentETag = enrollmentETag
            self.expectedEnrollmentVersion = expectedEnrollmentVersion
            self.responses = responses
        }
    }

    public static let maximumPDFBytes = 10_000_000
    public static let maximumSignatures = 8
    /// The characters of one drawing in Base64, as the contract bounds them.
    public static let maximumSignatureLength = 524_288

    public let evidence: Evidence
    public let pdf: Data

    public init(evidence: Evidence, pdf: Data) {
        self.evidence = evidence
        self.pdf = pdf
    }
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    /// Commits both parts together before sending. A second command cannot overwrite retained evidence.
    public func stageConsent(_ command: PendingConsentCommand, expectedScope: DeliveryScope) throws {
        try Task.checkCancellation()
        guard scope == expectedScope else { throw JournalError.wrongScope }
        let evidence = command.evidence
        guard (1...PendingConsentCommand.maximumPDFBytes).contains(command.pdf.count) else {
            throw JournalError.capacityExceeded
        }
        let bytes = try JSONEncoder().encode(evidence)
        guard bytes.count <= DeliveryJournalSchema.maximumConsentMetadataBytes else { throw JournalError.capacityExceeded }
        do {
            try database.transaction {
                guard try pendingConsentIdentity(for: evidence.enrollmentID, expectedScope: expectedScope) == nil else {
                    throw JournalError.receiptConflict
                }
                try database.execute(
                    "INSERT INTO pending_consent (enrollment_id, command_id, evidence, pdf) VALUES (?, ?, ?, ?)",
                    [
                        .text(evidence.enrollmentID.uuidString.lowercased()), .text(evidence.commandID.uuidString.lowercased()),
                        .blob(bytes), .blob(command.pdf)
                    ]
                )
                try checkByteLimit()
            }
        } catch let failure as DeliverySQLite.Failure where failure.code == SQLITE_FULL {
            throw JournalError.capacityExceeded
        }
    }

    /// Reads only the signed command for this enrollment and journal authority.
    public func pendingConsent(for enrollment: UUID, expectedScope: DeliveryScope) throws -> PendingConsentCommand? {
        try Task.checkCancellation()
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try database.query(
            "SELECT command_id, evidence, pdf FROM pending_consent WHERE enrollment_id = ?", [.text(enrollment.uuidString.lowercased())]
        ) { row in
            let evidence = try JSONDecoder().decode(PendingConsentCommand.Evidence.self, from: DeliverySQLite.blob(row, 1))
            guard evidence.enrollmentID == enrollment, try DeliverySQLite.text(row, 0) == evidence.commandID.uuidString.lowercased() else {
                throw JournalError.corruptJournal
            }
            return PendingConsentCommand(evidence: evidence, pdf: try DeliverySQLite.blob(row, 2))
        }.first
    }

    /// Discovery in a study's consent section does not need the signed evidence.
    public func pendingConsentIdentity(for enrollment: UUID, expectedScope: DeliveryScope) throws -> UUID? {
        try Task.checkCancellation()
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try database.query(
            "SELECT command_id FROM pending_consent WHERE enrollment_id = ?", [.text(enrollment.uuidString.lowercased())]
        ) { row in
            guard let id = try UUID(uuidString: DeliverySQLite.text(row, 0)) else { throw JournalError.corruptJournal }
            return id
        }.first
    }

    /// Call after validating the response to this exact POST. A late completion cannot remove its successor.
    /// An accepted consent ends the collection under the earlier ones in the same step.
    public func clearPendingConsent(
        enrollment: UUID, commandID: UUID, expectedScope: DeliveryScope, accepted receipt: Components.Schemas.ConsentRecordResponse? = nil
    ) throws {
        try Task.checkCancellation()
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try database.transaction {
            guard try pendingConsentIdentity(for: enrollment, expectedScope: expectedScope) == commandID else {
                return
            }
            try database.execute("DELETE FROM pending_consent WHERE enrollment_id = ?", [.text(enrollment.uuidString.lowercased())])
            if let receipt { try adoptConsent(receipt) }
        }
        try reclaimRetiredFiles()
    }
}
