//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


@Suite(.serialized)
struct StudyIntegrationTests { // swiftlint:disable:this type_body_length
    private static let listedGrants: [([String], [Components.Schemas.StudyGrant])] = [
        (["/Lab/researcher"], []),
        (["/Lab/admin"], []),
        (["/Lab/researcher", "/Lab/data-reader", "/Lab/principal-investigator"], [.dataReader, .principalInvestigator]),
        (["/Lab/researcher", "/Lab/audit-reader"], [.auditReader]),
        (["/Lab/admin", "/Lab/audit-reader", "/Lab/data-reader"], [.dataReader, .auditReader]),
        (["/Lab/researcher", "/Lab/data-exporter"], [.dataExporter]),
        (
            ["/Lab/researcher", "/Lab/principal-investigator", "/Lab/study-editor", "/Lab/audit-reader", "/Lab/data-exporter", "/Lab/data-reader"],
            [.dataReader, .dataExporter, .auditReader, .studyEditor, .principalInvestigator]
        ),
        // Grants of another team grant nothing here.
        (["/Lab/admin", "/Other/data-reader", "/Other/audit-reader"], [])
    ]

    @Test
    func createStudy() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()

            try await app.test(.POST, "\(apiBasePath)/groups/\(groupId)/studies", beforeRequest: { req in
                req.bearerAuth(token)
                try req.encodeJSONBody(createStudyRequestBody(title: "New Study"))
            }) { response in
                #expect(response.status == .created)

                let study = try response.content.decode(Components.Schemas.StudyResponse.self)
                #expect(study.id.isEmpty == false)
                #expect(study.details.sourceLanguage.rawValue == "en")
                let details = Dictionary(uniqueKeysWithValues: study.details.content.map { ($0.key.rawValue, $0.value) })
                #expect(details == ["en": StudyDetailContent(title: "New Study")])
                #expect(study.locales == [.enUS])
                #expect(study.icon == "heart")
                #expect(study.consent.isEmpty)
            }
        }
    }

    @Test
    func createStudyGroupNotFound() async throws {
        try await TestApp.withApp { app, token in
            let nonExistentId = UUID()

            try await app.test(.POST, "\(apiBasePath)/groups/\(nonExistentId)/studies", beforeRequest: { req in
                req.bearerAuth(token)
                try req.encodeJSONBody(createStudyRequestBody(title: "New Study"))
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func getStudy() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId, title: "Test Study")
            let studyId = try study.requireId()

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                #expect(responseStudy.id == studyId.uuidString)
                #expect(responseStudy.details.source.title == "Test Study")
                #expect(responseStudy.locales == [.enUS])
                #expect(responseStudy.icon == "heart")
                #expect(responseStudy.consent.isEmpty)
            }
        }
    }

    @Test
    func getStudyNotFound() async throws {
        try await TestApp.withApp { app, token in
            let nonExistentId = UUID()

            try await app.test(.GET, "\(apiBasePath)/studies/\(nonExistentId)", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func patchStudyTitle() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId, title: "Original Title")
            let studyId = try study.requireId()

            let patchBody: [String: Any] = [
                "details": [
                    "sourceLanguage": "en",
                    "content": ["en": ["title": "Updated Title"]]
                ] as [String: Any]
            ]

            try await app.test(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(patchBody)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                #expect(responseStudy.details.source.title == "Updated Title")
                #expect(responseStudy.locales == [.enUS])
                #expect(responseStudy.icon == "heart")
                #expect(responseStudy.consent.isEmpty)
            }
        }
    }

    @Test
    func patchStudyDetails() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId, title: "Test Study")
            let studyId = try study.requireId()

            let patchBody: [String: Any] = [
                "details": [
                    "sourceLanguage": "de",
                    "content": [
                        "en": ["title": "Test Study", "shortTitle": "TS", "explanationText": "A test study explanation"],
                        "de": ["title": "Teststudie"],
                        "zh-Hant": ["title": "測試研究"],
                        "pt-BR": ["title": "Estudo de teste"],
                        "ar": ["title": "دراسة تجريبية"]
                    ] as [String: Any]
                ] as [String: Any]
            ]

            try await app.test(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(patchBody)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                let details = Dictionary(uniqueKeysWithValues: responseStudy.details.content.map { ($0.key.rawValue, $0.value) })
                #expect(responseStudy.details.sourceLanguage.rawValue == "de")
                #expect(responseStudy.details.source.title == "Teststudie")
                #expect(Set(details.keys) == ["en", "de", "zh-Hant", "pt-BR", "ar"])
                #expect(details["en"]?.shortTitle == "TS")
                #expect(details["en"]?.explanationText == "A test study explanation")
                #expect(details["en"]?.shortExplanationText?.isEmpty != false)
                #expect(details["ar"]?.title == "دراسة تجريبية")
                #expect(responseStudy.locales == [.enUS])
                #expect(responseStudy.icon == "heart")
                #expect(responseStudy.consent.isEmpty)
            }
        }
    }

    @Test
    func patchStudyConsent() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId, title: "Consent Study")
            let studyId = try study.requireId()

            let patchBody: [String: Any] = [
                "consent": [
                    "en-US": [
                        "title": "Informed Consent",
                        "content": "# Informed Consent\n\nBy participating in this study, you agree to..."
                    ] as [String: Any]
                ] as [String: Any]
            ]

            try await app.test(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(patchBody)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                #expect(responseStudy.consent[.enUS]?.content == "# Informed Consent\n\nBy participating in this study, you agree to...")

                #expect(responseStudy.details.source.title == "Consent Study")
                #expect(responseStudy.locales == [.enUS])
                #expect(responseStudy.icon == "heart")
            }

            // Verify consent persists on GET
            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                #expect(responseStudy.consent[.enUS]?.content == "# Informed Consent\n\nBy participating in this study, you agree to...")
            }
        }
    }

    @Test
    func deleteStudy() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId)
            let studyId = try study.requireId()

            try await app.test(.DELETE, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
            }) { response in
                #expect(response.status == .noContent)
            }

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func deleteStudyNotFound() async throws {
        try await TestApp.withApp { app, token in
            let nonExistentId = UUID()

            try await app.test(.DELETE, "\(apiBasePath)/studies/\(nonExistentId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(UUID())\"")
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func listStudiesInGroup() async throws {
        try await TestApp.withApp(token: .researcher(groups: ["/Group 1/admin", "/Group 2/admin"])) { app, token in
            let group1 = try await GroupFixtures.createGroup(on: app.db, name: "Group 1")
            let group1Id = try group1.requireId()
            let group2 = try await GroupFixtures.createGroup(on: app.db, name: "Group 2")
            let group2Id = try group2.requireId()

            try await StudyFixtures.createStudy(on: app.db, groupId: group1Id, title: "Study A")
            try await StudyFixtures.createStudy(on: app.db, groupId: group1Id, title: "Study B")
            try await StudyFixtures.createStudy(on: app.db, groupId: group2Id, title: "Study C")

            try await app.test(.GET, "\(apiBasePath)/groups/\(group1Id)/studies", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let studies = try response.content.decode([Components.Schemas.StudyListItem].self)
                #expect(studies.count == 2)
            }

            try await app.test(.GET, "\(apiBasePath)/groups/\(group2Id)/studies", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let studies = try response.content.decode([Components.Schemas.StudyListItem].self)
                #expect(studies.count == 1)
                #expect(studies.first?.grants.isEmpty == true)
            }
        }
    }

    /// The listed grants are the caller's stored grants on the study, in catalog order; the team role grants none.
    @Test(arguments: listedGrants)
    func listedStudyGrantsAreTheStoredGrants(groups: [String], expected: [Components.Schemas.StudyGrant]) async throws {
        try await TestApp.withApp(token: .researcher(groups: groups)) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await StudyFixtures.createStudy(on: app.db, groupId: group, title: "Study A")
            let response = try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(group)/studies") { $0.bearerAuth(token) }
            #expect(response.status == .ok)
            let studies = try response.content.decode([Components.Schemas.StudyListItem].self)
            #expect(studies.map(\.grants) == [expected])
        }
    }

    @Test
    func patchStudyDeduplicatesLocales() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId)
            let studyId = try study.requireId()

            let patchBody: [String: Any] = [
                "locales": ["en-US", "de-DE", "en-US"]
            ]

            try await app.test(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(patchBody)
            }) { response in
                #expect(response.status == .ok)

                let responseStudy = try response.content.decode(Components.Schemas.StudyResponse.self)
                let deDE = LocalizationKey(language: .init(identifier: "de"), region: .germany)
                #expect(responseStudy.locales == [deDE, .enUS])
            }
        }
    }

    @Test
    func patchStudyWithInvalidLocale() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId)
            let studyId = try study.requireId()

            let patchBody: [String: Any] = [
                "locales": ["banana"]
            ]

            try await app.test(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(patchBody)
            }) { response in
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test(arguments: [
        #"{"sourceLanguage": "de", "content": {"en": {"title": "Missing source"}}}"#,
        #"{"sourceLanguage": "en", "content": {"en": {"title": "Lowercase region"}, "pt-br": {"title": "Estudo"}}}"#,
        #"{"sourceLanguage": "en-us", "content": {"en-us": {"title": "Lowercase source"}}}"#,
        #"{"sourceLanguage": "en", "content": {}}"#
    ])
    func patchStudyRejectsDetailsWithoutValidSourceLanguage(details: String) async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId(), title: "Unchanged")
            let studyId = try study.requireId()

            let response = try await app.sendRequest(.PATCH, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                try req.encodeJSONBody(["details": try JSONSerialization.jsonObject(with: Data(details.utf8))])
            })
            #expect(response.status == .badRequest)
            let stored = try #require(try await Study.find(studyId, on: app.db))
            #expect(stored.details == study.details)
            #expect(stored.draftRevision == study.draftRevision)
        }
    }

    private func createStudyRequestBody(title: String) -> [String: Any] {
        [
            "title": title,
            "sourceLanguage": "en",
            "icon": "heart"
        ] as [String: Any]
    }
}
