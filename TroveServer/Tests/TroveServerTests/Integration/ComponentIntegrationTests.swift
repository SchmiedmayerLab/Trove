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


@Suite(.serialized)
struct ComponentIntegrationTests {
    @Test
    func listComponentsEmpty() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/components", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let components = try response.content.decode([Components.Schemas.Component].self)
                #expect(components.isEmpty)
            }
        }
    }

    @Test
    func listComponentsWithData() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            try await ComponentFixtures.createHealthDataComponent(on: app.db, studyId: studyId)
            try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyId)
            try await ComponentFixtures.createInformationalComponent(on: app.db, studyId: studyId)

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/components", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .ok)

                let components = try response.content.decode([Components.Schemas.Component].self)
                #expect(components.count == 3)
            }
        }
    }

    @Test
    func listComponentsStudyNotFound() async throws {
        try await TestApp.withApp { app, token in
            let nonExistentId = UUID()

            try await app.test(.GET, "\(apiBasePath)/studies/\(nonExistentId)/components", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test
    func deleteComponent() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            let component = try await ComponentFixtures.createHealthDataComponent(
                on: app.db,
                studyId: studyId
            )
            let componentId = try component.requireId()
            let draftRevision = study.draftRevision

            try await app.test(.DELETE, "\(apiBasePath)/studies/\(studyId)/components/\(componentId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(draftRevision)\"")
            }) { response in
                #expect(response.status == .noContent)
            }

            try await app.test(.GET, "\(apiBasePath)/studies/\(studyId)/components", beforeRequest: { req in
                req.bearerAuth(token)
            }) { response in
                let components = try response.content.decode([Components.Schemas.Component].self)
                #expect(components.isEmpty)
            }
        }
    }

    @Test
    func deleteComponentNotFound() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let nonExistentId = UUID()
            let draftRevision = study.draftRevision

            try await app.test(.DELETE, "\(apiBasePath)/studies/\(studyId)/components/\(nonExistentId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(draftRevision)\"")
            }) { response in
                #expect(response.status == .notFound)
            }
        }
    }

    /// A component type without a route is rejected and changes nothing.
    @Test
    func unknownComponentTypeIsRejected() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let draftRevision = study.draftRevision
            let body: [String: Any] = [
                "name": "Custom",
                "data": ["sampleTypes": ["HKQuantityType;HKQuantityTypeIdentifierHeartRate"], "historicalDataCollection": ["enabled": false]]
            ]

            try await app.test(.POST, "\(apiBasePath)/studies/\(studyId)/components/custom-survey", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(draftRevision)\"")
                try req.encodeJSONBody(body)
            }) { response in
                #expect(response.status == .notFound)
            }

            #expect(try await Component.query(on: app.db).count() == 0)
            #expect(try await Study.find(studyId, on: app.db)?.draftRevision == draftRevision)
        }
    }

    /// Unknown members of study, component, schedule and study draft inputs, at the top level and inside their data,
    /// are rejected with a problem response before any change; the same inputs without them are accepted.
    @Test
    func unknownMembersOfDraftInputsAreRejected() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            let informational = try await ComponentFixtures.createInformationalComponent(on: app.db, studyId: studyId).requireId()
            let healthDataID = try await ComponentFixtures.createHealthDataComponent(on: app.db, studyId: studyId).requireId()
            let questionnaireID = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyId).requireId()
            let scheduleID = try await ComponentFixtures.createSchedule(on: app.db, componentId: informational).requireId()
            let base = "\(apiBasePath)/studies/\(studyId)"
            let studies = "\(apiBasePath)/groups/\(try group.requireId())/studies"
            let created: [String: Any] = ["title": "Second study", "sourceLanguage": "en-US", "icon": "heart"]
            let healthData: [String: Any] = [
                "name": "Heart Rate",
                "data": ["sampleTypes": ["HKQuantityType;HKQuantityTypeIdentifierHeartRate"], "historicalDataCollection": ["enabled": false]]
            ]
            let information: [String: Any] = ["name": "Welcome", "data": ["en-US": ["title": "Title", "content": "Content"]]]
            let schedule: [String: Any] = [
                "scheduleDefinition": ["type": "repeated", "pattern": ["type": "daily", "hour": 9]],
                "completionPolicy": "anytime",
                "notification": false
            ]
            let questionnaire: [String: Any] = ["name": "Survey", "data": ["questionnaire": "{}"]]
            let rejected: [(HTTPMethod, String, [String: Any])] = [
                (.POST, "\(base)/components/health-data", Self.adding(["customNamespace": true], to: healthData)),
                (.POST, "\(base)/components/health-data", Self.adding(["customNamespace": true], to: healthData, at: ["data"])),
                (.POST, "\(base)/components/health-data", Self.adding(["customNamespace": true], to: healthData, at: ["data", "historicalDataCollection"])),
                (.POST, "\(base)/components/informational", Self.adding(["customNamespace": true], to: information)),
                (.POST, "\(base)/components/informational", Self.adding(["customNamespace": true], to: information, at: ["data", "en-US"])),
                (.POST, "\(base)/components/questionnaire", Self.adding(["customNamespace": true], to: questionnaire)),
                (.POST, "\(base)/components/questionnaire", Self.adding(["customNamespace": true], to: questionnaire, at: ["data"])),
                (.POST, "\(base)/components/\(questionnaireID)/schedules", Self.adding(["customNamespace": true], to: schedule)),
                (.PUT, "\(base)/components/health-data/\(healthDataID)", Self.adding(["customNamespace": true], to: healthData, at: ["data"])),
                (.PUT, "\(base)/components/informational/\(informational)", Self.adding(["customNamespace": true], to: information)),
                (.PUT, "\(base)/components/informational/\(informational)", Self.adding(["customNamespace": true], to: information, at: ["data", "en-US"])),
                (.PUT, "\(base)/components/questionnaire/\(questionnaireID)", Self.adding(["customNamespace": true], to: questionnaire, at: ["data"])),
                (.PUT, "\(base)/components/\(informational)/schedules/\(scheduleID)", Self.adding(["customNamespace": true], to: schedule)),
                (.POST, studies, Self.adding(["customNamespace": true], to: created)),
                (.PATCH, base, ["icon": "heart", "customNamespace": true]),
                (.PATCH, base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study", "customNamespace": true]]]]),
                (.PATCH, base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study"]], "customNamespace": true]]),
                (.PATCH, base, ["consent": ["en-US": ["title": "Consent", "content": "Text", "customNamespace": true]]])
            ]
            let before = try await Self.draftState(studyId: studyId, on: app.db)
            for (method, path, body) in rejected {
                let response = try await app.sendRequest(method, path, beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(before.revision)\"")
                    try req.encodeJSONBody(body)
                })
                #expect(response.status == .badRequest, "\(method) \(path) \(body)")
                #expect(response.headers.contentType?.description.hasPrefix("application/problem+json") == true, "\(path)")
                #expect(!response.body.string.contains("customNamespace\":true"), "\(path)")
            }
            let after = try await Self.draftState(studyId: studyId, on: app.db)
            #expect(after.revision == before.revision && after.components == before.components && after.schedules == before.schedules)
            #expect(try await Study.query(on: app.db).count() == 1)

            let accepted: [(HTTPMethod, String, [String: Any], HTTPStatus)] = [
                (.POST, "\(base)/components/health-data", healthData, .created),
                (.POST, "\(base)/components/informational", information, .created),
                (.POST, "\(base)/components/questionnaire", questionnaire, .created),
                (.POST, "\(base)/components/\(questionnaireID)/schedules", schedule, .created),
                (.PUT, "\(base)/components/health-data/\(healthDataID)", healthData, .ok),
                (.PUT, "\(base)/components/informational/\(informational)", information, .ok),
                (.PUT, "\(base)/components/questionnaire/\(questionnaireID)", questionnaire, .ok),
                (.PUT, "\(base)/components/\(informational)/schedules/\(scheduleID)", schedule, .ok),
                (.POST, studies, created, .created),
                (.PATCH, base, ["icon": "heart"], .ok),
                (.PATCH, base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study"]]]], .ok),
                (.PATCH, base, ["consent": ["en-US": ["title": "Consent", "content": "Text"]]], .ok)
            ]
            for (method, path, body, status) in accepted {
                let revision = try await Self.draftState(studyId: studyId, on: app.db).revision
                let response = try await app.sendRequest(method, path, beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
                    try req.encodeJSONBody(body)
                })
                #expect(response.status == status, "\(method) \(path)")
            }
        }
    }

    /// Stored study details, consent and component content with a member their types do not declare still read,
    /// while a request carrying the same member is refused.
    @Test
    func storedContentWithUnknownMembersStillReads() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()
            study.consent[.enUS] = ConsentContent(title: "Consent", content: "Text")
            try await study.save(on: app.db)
            let informational = try await ComponentFixtures.createInformationalComponent(on: app.db, studyId: studyId).requireId()
            let questionnaire = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyId).requireId()
            for column in ["details", "consent"] {
                try await Self.addStoredMember(table: "studies", column: column, id: studyId, on: app.db)
            }
            for id in [informational, questionnaire] {
                try await Self.addStoredMember(table: "components", column: "data", id: id, on: app.db)
            }
            let base = "\(apiBasePath)/studies/\(studyId)"
            for path in [base, "\(base)/components/informational/\(informational)", "\(base)/components/questionnaire/\(questionnaire)"] {
                let response = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(token) })
                #expect(response.status == .ok, "\(path)")
                #expect(!response.body.string.contains("storedNamespace"), "\(path)")
            }
            let stored = try #require(try await Study.find(studyId, on: app.db))
            #expect(stored.consent[.enUS]?.title == "Consent")

            let revision = stored.draftRevision
            let refused = try await app.sendRequest(.PATCH, base, beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
                try req.encodeJSONBody(["consent": ["en-US": ["title": "Consent", "content": "Text", "storedNamespace": true]]])
            })
            #expect(refused.status == .badRequest)
            #expect(try await Study.find(studyId, on: app.db)?.draftRevision == revision)
        }
    }

    /// Adds `storedNamespace` to every stored content object: study details and their entries, consent and
    /// informational entries, and questionnaire content.
    private static func addStoredMember(table: String, column: String, id: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let postgres = sql.dialect.name == "postgresql"
        let row = try #require(try await sql.raw("""
            SELECT CAST(\(ident: column) AS TEXT) AS value FROM \(ident: table) WHERE id = \(bind: id)
            """)
            .first())
        let text = try row.decode(column: "value", as: String.self)
        func extend(_ value: Any) -> Any {
            if var object = value as? [String: Any] {
                object = object.mapValues(extend)
                if !Set(object.keys).isDisjoint(with: ["title", "questionnaire", "sourceLanguage"]) {
                    object["storedNamespace"] = true
                }
                return object
            }
            if let array = value as? [Any] {
                return array.map(extend)
            }
            return value
        }
        let extended = extend(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        let updated = String(decoding: try JSONSerialization.data(withJSONObject: extended), as: UTF8.self)
        #expect(updated.contains("storedNamespace"), "\(table).\(column)")
        let write: SQLQueryString = postgres
            ? "UPDATE \(ident: table) SET \(ident: column) = CAST(\(bind: updated) AS JSONB) WHERE id = \(bind: id)"
            : "UPDATE \(ident: table) SET \(ident: column) = \(bind: updated) WHERE id = \(bind: id)"
        try await sql.raw(write).run()
    }

    private static func adding(_ member: [String: Any], to body: [String: Any], at path: [String] = []) -> [String: Any] {
        guard let key = path.first else {
            return body.merging(member) { current, _ in current }
        }
        var body = body
        body[key] = adding(member, to: body[key] as? [String: Any] ?? [:], at: Array(path.dropFirst()))
        return body
    }

    private static func draftState(studyId: UUID, on database: any Database) async throws -> (revision: UUID, components: Int, schedules: Int) {
        let study = try #require(try await Study.find(studyId, on: database))
        return (study.draftRevision, try await Component.query(on: database).count(), try await ComponentSchedule.query(on: database).count())
    }

    @Test
    func deleteStudyCascadesComponents() async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let studyId = try study.requireId()

            try await ComponentFixtures.createHealthDataComponent(on: app.db, studyId: studyId)
            let draftRevision = study.draftRevision

            try await app.test(.DELETE, "\(apiBasePath)/studies/\(studyId)", beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(draftRevision)\"")
            }) { response in
                #expect(response.status == .noContent)
            }

            let remainingComponents = try await Component.query(on: app.db).all()
            #expect(remainingComponents.isEmpty)
        }
    }
}
