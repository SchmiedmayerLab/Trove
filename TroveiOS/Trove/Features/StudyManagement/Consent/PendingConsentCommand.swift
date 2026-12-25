//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import OpenAPIRuntime
import TroveAPIClient


extension PendingConsentCommand {
    func input() -> Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input {
        var parts: [Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input.Body.MultipartFormPayload] = [
            .presentation(.init(payload: .init(body: evidence.presentation))),
            .reviewedRevision(.init(payload: .init(body: evidence.reviewedRevision))),
            .consentData(.init(payload: .init(body: evidence.responses))),
            .clientCapabilities(.init(payload: .init(body: evidence.clientCapabilities))),
            .consentPDF(.init(payload: .init(body: HTTPBody(pdf)), filename: "consent.pdf"))
        ]
        if let reviewedBundleSHA256 = evidence.reviewedBundleSHA256 {
            parts.append(.reviewedBundleSha256(.init(payload: .init(body: HTTPBody(Data(reviewedBundleSHA256.utf8))))))
        }
        return .init(
            path: .init(enrollmentId: evidence.enrollmentID.uuidString),
            headers: .init(idempotencyKey: evidence.commandID.uuidString, ifMatch: evidence.enrollmentETag),
            body: .multipartForm(MultipartBody(parts))
        )
    }

    func validates(_ receipt: Components.Schemas.ConsentRecordResponse) -> Bool {
        UUID(uuidString: receipt.id) != nil
            && UUID(uuidString: receipt.enrollmentId) == evidence.enrollmentID && receipt.revision == evidence.reviewedRevision
            && receipt.presentation == evidence.presentation && receipt.userResponses == evidence.responses
            && evidence.expectedEnrollmentVersion > 0 && evidence.expectedEnrollmentVersion < Int64.max
            && receipt.acceptedEnrollmentVersion == evidence.expectedEnrollmentVersion + 1
    }
}
