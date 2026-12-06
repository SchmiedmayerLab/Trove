//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import ModelsR4
import OpenAPIRuntime


struct StudyRecordingDownload: Sendable {
    let body: HTTPBody
    let media: StudyRecordingMedia
}

/// Saved-file metadata comes from immutable custody evidence, never a storage response or a request parameter.
struct StudyRecordingMedia: Sendable {
    let format: RegisteredRecordingFormat
    let contentType: String
    /// Whether the recording is a file HealthKit stores with a clinical record, the one document that carries a source file.
    let isClinicalAttachment: Bool

    var contentDisposition: String {
        let base = contentType.split(separator: ";", maxSplits: 1).first.map(String.init) ?? contentType
        let suffix: String = switch base {
        case "text/csv": "csv"
        case "application/json", "application/fhir+json": "json"
        case "application/hl7-cda+xml": "xml"
        case "application/pdf": "pdf"
        case "image/jpeg": "jpg"
        case "image/png": "png"
        case "text/plain": "txt"
        default: "bin"
        }
        return "attachment; filename=recording.\(suffix)"
    }

    init(format: RegisteredRecordingFormat, mediaType: String, isClinicalAttachment: Bool = false) throws {
        // Only a clinical record's attachment carries a source file. Its source declares the media type, which must be one
        // header-safe value of the registry's pattern.
        guard format != .sourceFile || isClinicalAttachment, format.admits(mediaType: mediaType),
              (3...256).contains(mediaType.utf8.count), mediaType.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            throw ServerError.internalServerError("Recording media is unavailable")
        }
        self.format = format
        contentType = mediaType
        self.isClinicalAttachment = isClinicalAttachment
    }

    init(event: ValidatedExchangeEvent, outputFullURL: String) throws {
        let bundle = try JSONDecoder().decode(ModelsR4.Bundle.self, from: event.rawBytes)
        let entries = (bundle.entry ?? []).filter { $0.fullUrl?.value?.url.absoluteString == outputFullURL }
        guard entries.count == 1, case .documentReference(let document)? = entries.first?.resource,
              document.content.count == 1, let content = document.content.first,
              content.format?.system?.value?.url.absoluteString == FHIRRecordingProjection.formatSystem,
              let code = content.format?.code?.value?.string, let format = RegisteredRecordingFormat(rawValue: code),
              let media = content.attachment.contentType?.value?.string else {
            throw ServerError.internalServerError("Recording media is unavailable")
        }
        try self.init(format: format, mediaType: media, isClinicalAttachment: Self.isClinicalAttachment(document))
    }

    static func isClinicalAttachment(_ document: DocumentReference) -> Bool {
        document.meta?.profile?.contains(Profile.healthkitClinicalRecordAttachment) == true
    }
}


extension RegisteredRecordingFormat {
    /// Whether the registry admits `mediaType` for this format: one of the media types it names, or, for a format whose
    /// media type the source or the producer declares, a value its pattern matches as a whole.
    func admits(mediaType: String) -> Bool {
        guard let pattern = sourceDeclaredContentType?.pattern ?? declaredReleaseContentTypePattern else {
            return registeredContentTypes.contains(mediaType)
        }
        return mediaType.range(of: pattern, options: .regularExpression) == mediaType.startIndex..<mediaType.endIndex
    }
}
