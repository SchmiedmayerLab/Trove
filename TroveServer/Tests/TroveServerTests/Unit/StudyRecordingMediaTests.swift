//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveFHIRContract
import Testing
@testable import TroveServer


struct StudyRecordingMediaTests {
    static let registered = [
        "text/csv", "application/json", "application/octet-stream", "application/fhir+json",
        "application/fhir+json; fhirVersion=1.0", "application/fhir+json; fhirVersion=4.0", "application/hl7-cda+xml"
    ]

    @Test(arguments: registered)
    func registeredMediaPreservesItsExactRepresentation(media: String) throws {
        let format = try #require(RegisteredRecordingFormat.allCases.first { $0 != .sourceFile && $0.admits(mediaType: media) })
        let result = try StudyRecordingMedia(format: format, mediaType: media)
        #expect(result.contentType == media && !result.isClinicalAttachment)
        #expect(result.contentDisposition.hasPrefix("attachment; filename=recording."))
        #expect(!result.contentDisposition.contains("; fhirVersion"))
    }

    @Test(arguments: ["text/html", "application/json", "text/csv; charset=utf-8", "text/csv\r\nX-Injected: yes"])
    func formatMismatchAndUnregisteredMediaAreRefused(media: String) {
        #expect(throws: (any Error).self) {
            try StudyRecordingMedia(format: .locationTrackSamples, mediaType: media)
        }
    }

    @Test(arguments: registered + ["application/pdf"])
    func sourceFilesAreRefusedOutsideAClinicalRecordAttachment(media: String) {
        #expect(throws: (any Error).self) {
            try StudyRecordingMedia(format: .sourceFile, mediaType: media)
        }
    }

    @Test(arguments: [("application/pdf", "pdf"), ("image/png", "png"), ("text/plain; charset=\"utf-8\"", "txt"), ("model/x-example", "bin")])
    func clinicalRecordAttachmentKeepsTheMediaTypeItsSourceDeclared(media: String, suffix: String) throws {
        let result = try StudyRecordingMedia(format: .sourceFile, mediaType: media, isClinicalAttachment: true)
        #expect(result.contentType == media && result.isClinicalAttachment)
        #expect(result.contentDisposition == "attachment; filename=recording.\(suffix)")
    }

    @Test(arguments: ["Application/PDF", "application/pdf;name=x", "pdf", "text/plain; name=\"a\u{7}b\"", "a/" + String(repeating: "b", count: 300)])
    func clinicalRecordAttachmentRefusesMediaOutsideTheRegistryPattern(media: String) {
        #expect(throws: (any Error).self) {
            try StudyRecordingMedia(format: .sourceFile, mediaType: media, isClinicalAttachment: true)
        }
    }
}
