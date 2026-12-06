//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


@Suite(.serialized)
struct QuestionnaireComponentIntegrationTests {
    @Test
    func createQuestionnaireComponent() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let draftRevision = study.draftRevision

            try await app.test(
                .POST,
                "\(apiBasePath)/studies/\(studyId)/components/questionnaire",
                beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(draftRevision)\"")
                    try req.encodeJSONBody(createRequestBody(name: "Test Questionnaire"))
                }
            ) { response in
                #expect(response.status == .created)

                let component = try response.content.decode(
                    Components.Schemas.QuestionnaireComponentResponse.self
                )
                #expect(component.name == "Test Questionnaire")
                #expect(component.id.isEmpty == false)
            }
        }
    }

    @Test
    func getQuestionnaireComponent() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            let component = try await ComponentFixtures.createQuestionnaireComponent(
                on: app.db,
                studyId: studyId,
                name: "Test Questionnaire"
            )
            let componentId = try component.requireId()

            try await app.test(
                .GET,
                "\(apiBasePath)/studies/\(studyId)/components/questionnaire/\(componentId)",
                beforeRequest: { req in
                    req.bearerAuth(token)
                }
            ) { response in
                #expect(response.status == .ok)

                let responseComponent = try response.content.decode(
                    Components.Schemas.QuestionnaireComponentResponse.self
                )
                #expect(responseComponent.id == componentId.uuidString)
                #expect(responseComponent.name == "Test Questionnaire")
                #expect(responseComponent.draftRevision == study.draftRevision.uuidString)
            }
        }
    }

    @Test
    func getQuestionnaireComponentNotFound() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let nonExistentId = UUID()

            try await app.test(
                .GET,
                "\(apiBasePath)/studies/\(studyId)/components/questionnaire/\(nonExistentId)",
                beforeRequest: { req in
                    req.bearerAuth(token)
                }
            ) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func replaceUsesTheReadRevisionAndReturnsTheCommittedRevision() async throws {
        try await TestApp.withApp(grantorAuthority: AuthIntegrationTests.authority) { app, token in
            let (study, component) = try await PublicationReadinessTests.bilingualStudy(app: app, token: token)
            let stored = try await PublicationReadinessTests.questionnaire(study, component, app: app, token: token)
            let approved = try await app.approveLanguage(study, component, sha256: stored.sha256, language: "de", token: token)
            try #require(approved.status == .created)
            let approval = try approved.content.decode(Components.Schemas.QuestionnaireLanguageApproval.self)
            let original = try await PublicationReadinessTests.questionnaire(study, component, app: app, token: token)
            let revision = try #require(original.draftRevision)
            #expect(revision == stored.draftRevision)
            #expect(original.languageApprovals == [approval])

            let path = "\(apiBasePath)/studies/\(study)/components/questionnaire/\(component)"
            func replace(name: String) async throws -> TestingHTTPResponse {
                try await app.sendRequest(.PUT, path, beforeRequest: { request in
                    request.bearerAuth(token)
                    request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
                    try request.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(
                        name: name, data: original.data, administrationLanguages: ["en-US", "de"]
                    ))
                })
            }

            let response = try await replace(name: "Updated Name")
            try #require(response.status == .ok)
            let updated = try response.content.decode(Components.Schemas.QuestionnaireComponentResponse.self)
            let committed = try #require(try await Study.find(study, on: app.db)).draftRevision
            #expect(updated.draftRevision == committed.uuidString && updated.draftRevision != revision)
            #expect(updated.name == "Updated Name" && updated.data == original.data)
            #expect(updated.administrationLanguages == ["en-US", "de"] && updated.languageApprovals == [approval])

            #expect(try await replace(name: "Stale edit").status == .preconditionFailed)
            let reread = try await PublicationReadinessTests.questionnaire(study, component, app: app, token: token)
            #expect(reread == updated)
        }
    }

    @Test
    func multilingualResourceRoundTripsWithItsExactBytesAndLanguages() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            for fixture in try MultilingualQuestionnaireFixture.all() {
                let revision = try #require(try await Study.find(studyId, on: app.db)).draftRevision
                let created = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyId)/components/questionnaire", beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
                    try req.encodeJSONBody(Components.Schemas.QuestionnaireComponentInput(name: fixture.file, data: try fixture.content()))
                })
                #expect(created.status == .created)
                let component = try created.content.decode(Components.Schemas.QuestionnaireComponentResponse.self)
                let componentId = try #require(UUID(uuidString: component.id))
                #expect(Data(component.data.questionnaire.utf8) == (try fixture.bytes()))
                #expect(component.language == fixture.language)
                #expect(component.translationLanguages == fixture.translationLanguages)

                let stored = try #require(try await Component.find(componentId, on: app.db))
                guard case .questionnaire(let content) = stored.data else {
                    Issue.record("Expected one stored questionnaire resource")
                    continue
                }
                #expect(Data(content.questionnaire.utf8) == (try fixture.bytes()))

                let read = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(studyId)/components/questionnaire/\(componentId)", beforeRequest: { req in
                    req.bearerAuth(token)
                })
                let committed = try #require(try await Study.find(studyId, on: app.db)).draftRevision
                var expected = component
                expected.draftRevision = committed.uuidString
                #expect(try read.content.decode(Components.Schemas.QuestionnaireComponentResponse.self) == expected)
            }
        }
    }

    @Test
    func draftLanguagesAreReportedWithoutValidatingTheResource() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            try await app.test(
                .POST,
                "\(apiBasePath)/studies/\(study.requireId())/components/questionnaire",
                beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                    try req.encodeJSONBody(createRequestBody(name: "Unfinished"))
                }
            ) { response in
                #expect(response.status == .created)
                let component = try response.content.decode(Components.Schemas.QuestionnaireComponentResponse.self)
                #expect(component.data.questionnaire == "{}")
                #expect(component.language == nil)
                #expect(component.translationLanguages.isEmpty)
            }
        }
    }

    private func createRequestBody(name: String) -> [String: Any] {
        [
            "name": name,
            "data": [
                "questionnaire": "{}"
            ]
        ]
    }
}
