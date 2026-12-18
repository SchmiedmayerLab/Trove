//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


@Suite(.serialized)
struct EnrollmentIntegrationTests {
    /// The enrollment list names the study's participants and needs a data grant.
    private static let reader = TestApp.Token.researcher(groups: ["/Test Group/researcher", "/Test Group/data-reader"])

    @Test
    func listEnrollmentsEmpty() async throws {
        try await TestApp.withApp(token: Self.reader) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/enrollments", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let enrollments = try response.content.decode([Components.Schemas.EnrollmentResponse].self)
                #expect(enrollments.isEmpty)
            }
        }
    }

    @Test
    func listEnrollmentsReturnsAll() async throws {
        try await TestApp.withApp(token: Self.reader) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let participant = try await ParticipantFixtures.createParticipant(on: app.db)
            let participantId = try participant.requireId()

            let enrollment = Enrollment(
                participantId: participantId,
                studyId: studyId,
                currentRevision: 1
            )
            try await enrollment.save(on: app.db)

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/enrollments", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let enrollments = try response.content.decode([Components.Schemas.EnrollmentResponse].self)
                #expect(enrollments.count == 1)
                #expect(enrollments[0].studyId == studyId.uuidString)
                #expect(enrollments[0].participantId == participantId.uuidString)
                #expect(enrollments[0].currentRevision == 1)
            }
            // Each list records its disclosure in the study's scope; a refused list records none.
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Test Group/admin"])
            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/enrollments", beforeRequest: { req in
                req.bearerAuth(administrator)
            }) { response in
                #expect(response.status == .forbidden)
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let disclosures = try await sql.raw("""
                SELECT study_id FROM audit_events WHERE action = 'study.enrollments.disclosure'
                """)
                .all(decodingColumn: "study_id", as: UUID.self)
            #expect(disclosures == [studyId])
        }
    }
}
