//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveStudyDefinition
import OpenAPIRuntime
import TroveAPIClient


/// Retained only for its authenticated session; never regenerated while the outcome is uncertain.
struct PendingConsentCommand: Sendable, Equatable {
    static let maximumPDFBytes = 10_000_000
    /// What the app declares with every consent. The server refuses the adoption of a revision that needs others.
    static let clientCapabilities = Components.Schemas.ClientCapabilities(
        definitionSchemaVersions: ["\(StudyDefinition.schemaVersion)"],
        executionCapabilities: ["grove-questionnaire-core-v2"]
    )

    let session: KeycloakSessionSnapshot
    let enrollmentID: String
    let commandID: UUID
    let reviewedRevision: Int
    /// The published bundle of a newer revision; nil when the consent is for the adopted revision.
    let reviewedBundleSHA256: String?
    let presentation: Components.Schemas.ConsentPresentationReference
    let enrollmentETag: String
    let expectedEnrollmentVersion: Int64
    let responses: Components.Schemas.UserResponses
    let pdf: Data

    func input() -> Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input {
        var parts: [Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input.Body.MultipartFormPayload] = [
            .presentation(.init(payload: .init(body: presentation))),
            .reviewedRevision(.init(payload: .init(body: reviewedRevision))),
            .consentData(.init(payload: .init(body: responses))),
            .clientCapabilities(.init(payload: .init(body: Self.clientCapabilities))),
            .consentPDF(.init(payload: .init(body: HTTPBody(pdf)), filename: "consent.pdf"))
        ]
        if let reviewedBundleSHA256 {
            parts.append(.reviewedBundleSha256(.init(payload: .init(body: HTTPBody(Data(reviewedBundleSHA256.utf8))))))
        }
        return .init(
            path: .init(enrollmentId: enrollmentID),
            headers: .init(idempotencyKey: commandID.uuidString, ifMatch: enrollmentETag),
            body: .multipartForm(MultipartBody(parts))
        )
    }

    func validates(_ receipt: Components.Schemas.ConsentRecordResponse) -> Bool {
        UUID(uuidString: receipt.id) != nil
            && receipt.enrollmentId == enrollmentID && receipt.revision == reviewedRevision
            && receipt.presentation == presentation && receipt.userResponses == responses
            && expectedEnrollmentVersion > 0 && expectedEnrollmentVersion < Int64.max
            && receipt.acceptedEnrollmentVersion == expectedEnrollmentVersion + 1
    }
}


extension Components.Schemas.RevisionOffer {
    /// The server accepts consent to a newer revision only with the digest of the bundle that revision publishes.
    func reviewedBundleSHA256(for presentation: Components.Schemas.ConsentPresentationResponse) throws -> String? {
        guard enrollmentStateVersion == presentation.enrollmentStateVersion else {
            throw ConsentFailure.reviewRequired
        }
        guard presentation.revision != currentRevision else {
            return nil
        }
        guard let offeredRevision, let offeredBundleSha256 else {
            throw ConsentFailure.accessDenied
        }
        guard offeredRevision == presentation.revision else {
            throw ConsentFailure.reviewRequired
        }
        return offeredBundleSha256
    }
}
