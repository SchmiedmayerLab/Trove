//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// A draft instrument's licensing and source metadata, and its authoring source, stay within the study's team.
struct InstrumentMetadataScopeTests {
    private static let copyright = "Synthetic license: use limited to the owning study team"
    private static let publisher = "Synthetic Instrument Publisher"
    private static let derivedFrom = "https://instruments.example.test/fhir/Questionnaire/licensed-source"

    private static func questionnaire(id: UUID) -> String {
        """
        {
          "resourceType": "Questionnaire",
          "id": "\(id.uuidString)",
          "url": "https://example.test/fhir/Questionnaire/\(id.uuidString)",
          "version": "1.0.0",
          "status": "draft",
          "language": "en-US",
          "title": "Licensed instrument",
          "publisher": "\(publisher)",
          "copyright": "\(copyright)",
          "derivedFrom": ["\(derivedFrom)"],
          "item": [{"linkId": "q1", "text": "How are you?", "type": "string"}]
        }
        """
    }

    private static func createSourceJob(
        in app: Application, studyID: UUID, revision: UUID, owner: String
    ) async throws -> Components.Schemas.AuthoringJob {
        let job = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/authoring-jobs", beforeRequest: { request in
            request.bearerAuth(owner)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
            try request.encodeJSONBody(Components.Schemas.AuthoringSourceInput(
                requestId: UUID().uuidString, format: .text, sourceBase64: Data("Synthetic licensed source".utf8).base64EncodedString()
            ))
        })
        try #require(job.status == .ok)
        return try job.content.decode(Components.Schemas.AuthoringJob.self)
    }

    private static func verifyOwnerReads(in app: Application, owner: String, instrument: String, source: String) async throws {
        for path in [instrument, source] {
            try await app.test(.GET, path, beforeRequest: { $0.bearerAuth(owner) }) { response in
                #expect(response.status == .ok, "\(path)")
            }
        }
        let ownerInstrument = try await app.sendRequest(.GET, instrument, beforeRequest: { $0.bearerAuth(owner) })
        for value in [Self.copyright, Self.publisher, Self.derivedFrom] {
            #expect(ownerInstrument.body.string.contains(value), "The owning team reads \(value)")
        }
    }

    private static func verifyOutsiderReads(
        _ paths: [(String, HTTPStatus)], in app: Application, outsider: String, sourceDigest: String
    ) async throws {
        for (path, status) in paths {
            try await app.test(.GET, path, beforeRequest: { $0.bearerAuth(outsider) }) { response in
                #expect(response.status == status, "\(path)")
                for value in [Self.copyright, Self.publisher, Self.derivedFrom, sourceDigest] {
                    #expect(!response.body.string.contains(value), "\(path) withholds \(value)")
                }
            }
        }
    }

    private static func verifyDeniedAuthoring(
        in app: Application, study: Study, componentID: UUID, outsider: String, sourceDigest: String
    ) async throws {
        let studyID = try study.requireId()
        let revision = study.draftRevision
        let component = "\(apiBasePath)/studies/\(studyID)/components/\(componentID)"
        let questionnaire = "\(apiBasePath)/studies/\(studyID)/components/questionnaire/\(componentID)"
        let replacement = Components.Schemas.QuestionnaireComponentInput(
            name: "Changed by another team", data: .init(questionnaire: Self.questionnaire(id: UUID())), administrationLanguages: ["en-US"]
        )
        try await app.test(.PUT, questionnaire, beforeRequest: { request in
            request.bearerAuth(outsider)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
            try request.encodeJSONBody(replacement)
        }) { response in
            verifyWithheldMetadata(response.body.string, sourceDigest: sourceDigest)
            #expect(response.status == .forbidden)
        }
        try await app.test(.POST, "\(component)/observation-preview", beforeRequest: { request in
            request.bearerAuth(outsider)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
            try request.encodeJSONBody(Components.Schemas.QuestionnaireObservationPreviewInput(item: []))
        }) { response in
            verifyWithheldMetadata(response.body.string, sourceDigest: sourceDigest)
            #expect(response.status == .forbidden)
        }
        try await app.test(.POST, "\(component)/validations", beforeRequest: { $0.bearerAuth(outsider) }) { response in
            verifyWithheldMetadata(response.body.string, sourceDigest: sourceDigest)
            #expect(response.status == .forbidden)
        }
        let unchanged = try #require(try await Study.find(studyID, on: app.db))
        #expect(unchanged.draftRevision == revision)
        let stored = try #require(try await Component.find(componentID, on: app.db))
        #expect(stored.name == "Licensed")
        #expect(stored.data == .questionnaire(.init(questionnaire: Self.questionnaire(id: componentID))))
        #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
        #expect(try await PublishedStudy.query(on: app.db).count() == 0)
        #expect(try await TaskCompletionFixture.count("task_completions", on: app) == 0)
    }

    private static func verifyWithheldMetadata(_ body: String, sourceDigest: String) {
        for value in [copyright, publisher, derivedFrom, sourceDigest] {
            #expect(!body.contains(value))
        }
    }

    @Test
    func licensingAndSourceMetadataStayWithinTheStudyTeam() async throws {
        let app = try await TestApp.makeApplication()
        do {
            let authority = GrantorAuthorityProvider { actor in
                .init(
                    issuer: actor.issuer,
                    subject: actor.subject,
                    enabled: true,
                    roles: [TestApp.researcherRole],
                    groups: actor.subject == "owner" ? ["/Test Group/admin"] : ["/Other Group/admin"]
                )
            }
            let keys = try await TestApp.configureTesting(
                app, grantorAuthority: authority, authoringExtractor: AuthoringExtractor { _, _ in .synthetic([]) }
            )
            let group = try await GroupFixtures.createGroup(on: app.db)
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other Group")
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let otherStudy = try await StudyFixtures.createStudy(on: app.db, groupId: other.requireId())
            let studyID = try study.requireId()
            let componentID = UUID()
            try await Component(
                studyId: studyID, data: .questionnaire(.init(questionnaire: Self.questionnaire(id: componentID))), name: "Licensed", id: componentID
            )
            .create(on: app.db)
            let owner = try await TestApp.signToken(keys: keys, subject: "owner", roles: [TestApp.researcherRole], groups: ["/Test Group/admin"])
            let outsider = try await TestApp.signToken(
                keys: keys, subject: "outsider", roles: [TestApp.researcherRole], groups: ["/Other Group/admin"]
            )

            let job = try await Self.createSourceJob(in: app, studyID: studyID, revision: study.draftRevision, owner: owner)
            let instrument = "\(apiBasePath)/studies/\(studyID)/components/questionnaire/\(componentID)"
            let source = "\(apiBasePath)/studies/\(studyID)/authoring-jobs/\(job.id)"

            try await Self.verifyOwnerReads(in: app, owner: owner, instrument: instrument, source: source)

            let otherStudyID = try otherStudy.requireId()
            let outside: [(String, HTTPStatus)] = [
                (instrument, .forbidden), (source, .forbidden), ("\(apiBasePath)/studies/\(studyID)/components", .forbidden),
                ("\(apiBasePath)/studies/\(otherStudyID)/components/questionnaire/\(componentID)", .notFound),
                ("\(apiBasePath)/studies/\(otherStudyID)/authoring-jobs/\(job.id)", .notFound)
            ]
            try await Self.verifyOutsiderReads(outside, in: app, outsider: outsider, sourceDigest: job.sourceDigest)
            try await Self.verifyDeniedAuthoring(in: app, study: study, componentID: componentID, outsider: outsider, sourceDigest: job.sourceDigest)
            try await Self.verifyOwnerReads(in: app, owner: owner, instrument: instrument, source: source)
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }
}
