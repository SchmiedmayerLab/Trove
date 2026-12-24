// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// The limits as the assembled application applies them, after the middlewares that read bodies under their own limits.
@Suite(.serialized)
struct RequestBodyLimitIntegrationTests {
    private static let subject = "body-limit-participant"
    private static let signatureIDs = (1...ConsentResponseRequirements.maximumSignatures).map { "signature-\($0)" }

    /// Trailing whitespace keeps the JSON valid, so only its size can refuse the request.
    private static func padded(_ value: [String: Any], to count: Int) throws -> ByteBuffer {
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(Data(repeating: 0x20, count: count - data.count))
        return ByteBuffer(data: data)
    }

    private static func enrollmentWithAllSignatures(on app: Application) async throws -> Enrollment {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
        let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        try await PublishedStudyFixtures.createPublishedStudy(
            on: app.db,
            studyId: try study.requireId(),
            revision: 1,
            consentSnapshot: .init([.enUS: signatureIDs.map { "<signature id=\($0) />" }.joined(separator: "\n\n")])
        )
        let enrollment = Enrollment(participantId: try participant.requireId(), studyId: try study.requireId(), currentRevision: 1)
        try await enrollment.save(on: app.db)
        return enrollment
    }

    /// The drawings consist of slashes, which the encoder escapes, so they take the most space a signature can.
    private static func signedResponses(signatureLength: Int) -> [String: Any] {
        let signature: [String: Any] = [
            "name": ["givenName": "Test", "familyName": "Participant"],
            "signature": String(repeating: "/", count: signatureLength),
            "size": [200, 100]
        ]
        return ["toggles": [:], "selects": [:], "signatures": Dictionary(uniqueKeysWithValues: signatureIDs.map { ($0, signature) })]
    }

    @Test
    func defaultLimitAppliesOnlyWhereNoOtherLimitDoes() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupID = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupID)
            let studyID = try study.requireId()
            let limit = RequestBodyLimitMiddleware.limit

            for (count, status) in [(limit, HTTPResponseStatus.created), (limit + 1, .payloadTooLarge)] {
                try await app.test(.POST, "\(apiBasePath)/groups/\(groupID)/studies", beforeRequest: { request in
                    request.bearerAuth(token)
                    request.headers.contentType = .json
                    request.body = try Self.padded(["title": "Bounded", "sourceLanguage": "en", "icon": "heart"], to: count)
                }) { response in
                    #expect(response.status == status)
                }
            }
            #expect(try await Study.query(on: app.db).count() == 2)

            // Questionnaires have a larger limit, applied by an earlier middleware.
            try await app.test(.POST, "\(apiBasePath)/studies/\(studyID)/components/questionnaire", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.contentType = .json
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                request.body = try Self.padded(["name": "Large", "data": ["questionnaire": "{}"]], to: limit + 1)
            }) { response in
                #expect(response.status == .created)
            }
        }
    }

    @Test
    func largestConsentIsAccepted() async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            let id = try await Self.enrollmentWithAllSignatures(on: app).requireId()
            let presentation = try await ConsentRequestFixtures.presentation(on: app, enrollmentID: id.uuidString, token: token)

            func submit(signatureLength: Int, pdfBytes: Int, expecting status: HTTPResponseStatus) async throws {
                var pdf = Data("%PDF-1.4 ".utf8)
                pdf.append(Data(repeating: 0x20, count: pdfBytes - pdf.count))
                try await app.test(.POST, "\(apiBasePath)/participant/enrollments/\(id)/consents", beforeRequest: { request in
                    request.bearerAuth(token)
                    try request.encodeMultipartConsentBody(
                        commandID: UUID(),
                        enrollmentETag: presentation.enrollmentETag,
                        consentData: Self.signedResponses(signatureLength: signatureLength),
                        presentation: presentation.presentation,
                        pdfData: pdf
                    )
                }) { response in
                    #expect(response.status == status)
                }
            }

            let signatureLength = ConsentResponseRequirements.maximumSignatureLength
            let pdfBytes = RequestBodyLimitMiddleware.consentPDFBytes
            try await submit(signatureLength: signatureLength + 1, pdfBytes: pdfBytes, expecting: .badRequest)
            try await submit(signatureLength: signatureLength, pdfBytes: pdfBytes + 1, expecting: .badRequest)
            #expect(try await EnrollmentConsent.query(on: app.db).count() == 0)
            try await submit(signatureLength: signatureLength, pdfBytes: pdfBytes, expecting: .created)
        }
    }

    @Test(arguments: [true, false])
    func oversizedConsentDataIsRefused(declaresLength: Bool) async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            let enrollmentID = UUID()
            var submission = TestingHTTPRequest(
                method: .POST,
                url: .init(string: "\(apiBasePath)/participant/enrollments/\(enrollmentID)/consents"),
                headers: [:],
                body: ByteBuffer()
            )
            submission.bearerAuth(token)
            try submission.encodeMultipartConsentBody(
                commandID: UUID(),
                enrollmentETag: EnrollmentStateTag.make(enrollmentID: enrollmentID, version: 1),
                consentData: [
                    "toggles": [:],
                    "selects": ["choice": String(repeating: "a", count: RequestBodyLimitMiddleware.consentBytes)],
                    "signatures": [:]
                ],
                presentation: nil
            )
            if declaresLength {
                submission.headers.replaceOrAdd(name: .contentLength, value: String(submission.body.readableBytes))
            }
            let request = Request(
                application: app,
                method: submission.method,
                url: submission.url,
                headersNoUpdate: submission.headers,
                collectedBody: submission.body,
                on: app.eventLoopGroup.next()
            )
            let response = try await app.responder.respond(to: request).get()
            #expect(response.status == .payloadTooLarge)
        }
    }
}
