//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


enum ConsentFailure: Error, Equatable, Sendable {
    case unavailable
    case invalidPresentation
    case incomplete
    case preparationFailed
    case pdfTooLarge
    case signatureTooLarge
    case signInRequired
    case accessDenied
    case reviewRequired
    /// The server refused the submission for good. A record of an earlier attempt can still exist.
    case refused
    /// The server refused the size of the whole submission. The device checks the document alone before it sends one.
    case submissionTooLarge
    case outcomeUnknown
    case pendingOtherReview
    case historicalReceipt

    /// Whether sending the same submission again can never succeed.
    var isRefusal: Bool { [.refused, .submissionTooLarge, .accessDenied].contains(self) }

    var message: LocalizedStringResource {
        switch self {
        case .unavailable: "Consent could not be loaded. Please try again."
        case .invalidPresentation: "This consent presentation cannot be safely displayed."
        case .incomplete: "Complete the required consent fields before submitting."
        case .preparationFailed: "Your consent document could not be prepared. Please try again."
        case .pdfTooLarge: "The consent document is larger than 10 MB and cannot be submitted. Please contact the study team."
        case .signatureTooLarge: "A signature contains too much drawing data. Clear it and sign again."
        case .signInRequired: "Sign in again to continue reviewing consent."
        case .accessDenied: "You cannot submit consent for this study at this time."
        case .reviewRequired: "Enrollment or consent has changed. Review the current status before submitting again."
        case .refused: "The study did not accept your consent. Review it and submit it again."
        case .submissionTooLarge: "Your consent is too large to submit. Please contact the study team."
        case .outcomeUnknown: "Submission could not be confirmed. Retry the same submission to check its result."
        case .pendingOtherReview: "Resolve the pending consent submission before opening another review."
        case .historicalReceipt: "Consent already exists, but its exact presentation cannot be verified here. Contact the study team."
        }
    }
}
