// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import Testing
import TroveAPITypes
@testable import TroveServer


struct ClinicalRecordAttachmentSelectionTests {
    private static let clinicalType = "HKClinicalTypeIdentifierClinicalNoteRecord"

    private static func output(_ address: String, profile: String, format: RegisteredRecordingFormat) throws -> ClinicalGrantStore.Output {
        .init(
            fullURL: address,
            profile: profile,
            measurementBounds: try .init(start: Date(timeIntervalSince1970: 1_800_000_000), end: Date(timeIntervalSince1970: 1_800_000_060)),
            codeSystem: FHIRRecordingProjection.formatSystem,
            code: format.rawValue,
            sourceTypeIdentifier: clinicalType
        )
    }

    @Test
    func attachmentIsCollectedUnderItsRecordsRequirementAndClock() throws {
        let attachment = try Self.output("urn:uuid:a", profile: FHIRRecordingProjection.clinicalAttachmentProfile, format: .sourceFile)
        #expect(attachment.collectionProfile == CollectionObservationProfile.clinicalDocument.rawValue)
        #expect(attachment.timeBasis == .clinicalRecordDownload && !attachment.lacksRowEvidence && !attachment.isWorkoutRoute)
    }

    @Test
    func recordAndItsAttachmentsAreSelectedTogether() throws {
        let document = try #require(Profile.healthkitClinicalRecordDocument.value?.url.absoluteString)
        let outputs = [
            try Self.output("urn:uuid:document", profile: document, format: .providerIssuedFHIRJSON),
            try Self.output("urn:uuid:first", profile: FHIRRecordingProjection.clinicalAttachmentProfile, format: .sourceFile),
            try Self.output("urn:uuid:second", profile: FHIRRecordingProjection.clinicalAttachmentProfile, format: .sourceFile)
        ]
        try ClinicalGrantStore.requireCompleteSelection(Set(outputs.map(\.fullURL)), outputs: outputs)
        for partial in [["urn:uuid:document"], ["urn:uuid:first"], ["urn:uuid:document", "urn:uuid:second"]] {
            #expect(throws: ServerError.self) { try ClinicalGrantStore.requireCompleteSelection(Set(partial), outputs: outputs) }
        }
        // A record without attachments keeps its single-document selection.
        try ClinicalGrantStore.requireCompleteSelection(["urn:uuid:document"], outputs: [outputs[0]])
    }
}
