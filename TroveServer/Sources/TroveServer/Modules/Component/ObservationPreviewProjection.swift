//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ModelsR4
import TroveAPIServer


/// Projects synthetic preview answers to the Observation fields that extraction would emit.
///
/// The projection needs Grove's questionnaire observation preview, which the pinned Grove release does not provide yet.
/// Until a Grove release provides it, the preview endpoint authorizes, checks the draft revision and evaluates the
/// answers, then reports that measurement extraction is unavailable.
enum ObservationPreviewProjection {
    /// Whether the pinned Grove release can project preview measurements.
    static let isAvailable = false

    static func readings(
        questionnaire: ModelsR4.Questionnaire,
        responseItems: [QuestionnaireResponseItem]
    ) throws -> [Components.Schemas.QuestionnaireObservationPreviewReading] {
        throw ServerError(
            status: .notImplemented,
            title: "Questionnaire Observation Preview",
            detail: "This server cannot extract preview measurements yet."
        )
    }
}
