//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient


extension ConsentModelTests {
    @Test
    func deferredConsentHasAnUnknownOutcome() {
        let deferred = Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output.serviceUnavailable(.init(
            headers: .init(retryAfter: "30"),
            body: .applicationProblemJson(.init(title: "Consent Time Not Reached", status: 503))
        ))
        #expect(throws: ConsentFailure.outcomeUnknown) { try ConsentModel.record(from: deferred) }
    }

    @Test
    func oversizedConsentIsRefused() {
        let refused = Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output.contentTooLarge(.init(
            body: .applicationProblemJson(.init(title: "Request Too Large", status: 413))
        ))
        #expect(throws: ConsentFailure.submissionTooLarge) { try ConsentModel.record(from: refused) }
    }

    @Test
    func sizeFailuresAreTranslated() {
        for failure in [ConsentFailure.pdfTooLarge, .signatureTooLarge] {
            var german = failure.message
            german.locale = Locale(identifier: "de")
            let translated = String(localized: german)
            #expect(translated != german.key)
        }
    }
}
