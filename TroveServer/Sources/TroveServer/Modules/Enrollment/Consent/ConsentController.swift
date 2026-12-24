//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import OpenAPIRuntime
import TroveAPIServer


/// The parts of one consent submission; unknown parts are ignored.
private struct ConsentSubmissionForm {
    typealias Body = MultipartBody<Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input.Body.MultipartFormPayload>

    var userResponses: UserResponses?
    var pdfData: Data?
    var reviewedRevision: Int?
    var reviewedBundleDigest: String?
    var presentation: Components.Schemas.ConsentPresentationReference?
    var capabilities: Components.Schemas.ClientCapabilities?

    static func read(_ body: Body) async throws -> Self {
        do {
            return try await parts(of: body)
        } catch is CancellationError {
            throw CancellationError()
        } catch BoundedRequestBody.ReadError.tooLarge {
            throw ServerError.requestTooLarge
        } catch {
            // Only request-body consumption is inside this boundary. Storage and
            // domain failures below must retain their server error classification.
            throw ServerError.invalidRequestBody
        }
    }

    private static func parts(of body: Body) async throws -> Self {
        var form = Self()
        for try await part in body {
            switch part {
            case .presentation(let payload): form.presentation = payload.payload.body
            case .reviewedRevision(let payload): form.reviewedRevision = payload.payload.body
            case .reviewedBundleSha256(let payload):
                form.reviewedBundleDigest = try await String(decoding: Data(collecting: payload.payload.body, upTo: 64), as: UTF8.self)
            case .consentData(let payload): form.userResponses = UserResponses(payload.payload.body)
            case .consentPDF(let payload):
                form.pdfData = try await Data(collecting: payload.payload.body, upTo: RequestBodyLimitMiddleware.consentPDFBytes)
            case .clientCapabilities(let payload): form.capabilities = payload.payload.body
            case .undocumented: break
            }
        }
        return form
    }
}


extension Controller {
    func getParticipantEnrollmentsEnrollmentIdConsentPresentation(
        _ input: Operations.GetParticipantEnrollmentsEnrollmentIdConsentPresentation.Input
    ) async throws -> Operations.GetParticipantEnrollmentsEnrollmentIdConsentPresentation.Output {
        let enrollmentID = try input.path.enrollmentId.requireId()
        let snapshot = try await consentService.getPresentation(
            enrollmentId: enrollmentID, locale: input.query.locale, revision: input.query.revision
        )
        let presentation = snapshot.presentation
        return .ok(.init(body: .json(.init(
            presentation: .init(presentationId: presentation.presentationID.uuidString, locale: presentation.locale, digest: presentation.digest),
            revision: presentation.revision,
            markdown: presentation.markdown,
            enrollmentStateVersion: snapshot.enrollmentVersion,
            enrollmentETag: EnrollmentStateTag.make(enrollmentID: enrollmentID, version: snapshot.enrollmentVersion)
        ))))
    }

    func getParticipantEnrollmentsEnrollmentIdConsents(
        _ input: Operations.GetParticipantEnrollmentsEnrollmentIdConsents.Input
    ) async throws -> Operations.GetParticipantEnrollmentsEnrollmentIdConsents.Output {
        let enrollmentId = try input.path.enrollmentId.requireId()
        let records = try await consentService.listConsents(enrollmentId: enrollmentId)
        return .ok(.init(body: .json(try records.map { try .init($0) })))
    }

    func postParticipantEnrollmentsEnrollmentIdConsents(
        _ input: Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Input
    ) async throws -> Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output {
        let enrollmentId = try input.path.enrollmentId.requireId()
        let commandID = try input.headers.idempotencyKey.requireId()
        let expectedVersion = try EnrollmentStateTag.parse(input.headers.ifMatch, enrollmentID: enrollmentId)
        guard case .multipartForm(let multipartBody) = input.body else {
            throw ServerError.badRequest("Request body must be multipart/form-data")
        }

        let form = try await ConsentSubmissionForm.read(multipartBody)
        guard let userResponses = form.userResponses, let pdfData = form.pdfData, let reviewedRevision = form.reviewedRevision,
              reviewedRevision > 0, let presentationReference = form.presentation else {
            throw ServerError.badRequest("Request must include consentData, consentPDF, presentation, and a positive reviewedRevision")
        }

        let record = try await consentService.createConsent(
            enrollmentId: enrollmentId,
            commandID: commandID,
            expectedEnrollmentVersion: expectedVersion,
            reviewedRevision: reviewedRevision,
            presentationProof: .init(
                presentationID: try presentationReference.presentationId.requireId(),
                locale: presentationReference.locale,
                digest: presentationReference.digest
            ),
            userResponses: userResponses,
            pdfData: pdfData,
            reviewedBundleDigest: form.reviewedBundleDigest,
            clientCapabilities: form.capabilities
        )
        return .created(.init(body: .json(try .init(record))))
    }

    func getParticipantEnrollmentsEnrollmentIdConsentsConsentIdPdf(
        _ input: Operations.GetParticipantEnrollmentsEnrollmentIdConsentsConsentIdPdf.Input
    ) async throws -> Operations.GetParticipantEnrollmentsEnrollmentIdConsentsConsentIdPdf.Output {
        let enrollmentId = try input.path.enrollmentId.requireId()
        let consentId = try input.path.consentId.requireId()
        let data = try await consentService.getConsentPDF(enrollmentId: enrollmentId, consentId: consentId)
        return .ok(.init(
            headers: .init(contentDisposition: "attachment; filename=\"consent-\(consentId).pdf\""),
            body: .pdf(HTTPBody(data))
        ))
    }
}
