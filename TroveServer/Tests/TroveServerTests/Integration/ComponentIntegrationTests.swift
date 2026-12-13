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


extension ComponentIntegrationTests {
    private struct DraftState: Equatable {
        let revision: UUID
        let components: Int
        let schedules: Int
    }

    private struct DraftRoutes {
        let base: String
        let studies: String
        let informational: UUID
        let healthDataID: UUID
        let questionnaireID: UUID
        let scheduleID: UUID
    }

    private struct DraftRequest {
        let method: HTTPMethod
        let path: String
        let body: [String: Any]
        let status: HTTPStatus

        init(_ method: HTTPMethod, _ path: String, _ body: [String: Any], status: HTTPStatus = .badRequest) {
            self.method = method
            self.path = path
            self.body = body
            self.status = status
        }
    }

    private struct DraftBodies {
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
    }

    private static func rejectedRequests(_ routes: DraftRoutes) -> [DraftRequest] {
        let bodies = DraftBodies()
        let extra = ["customNamespace": true]
        return [
            .init(.POST, "\(routes.base)/components/health-data", Self.adding(extra, to: bodies.healthData)),
            .init(.POST, "\(routes.base)/components/health-data", Self.adding(extra, to: bodies.healthData, at: ["data"])),
            .init(
                .POST,
                "\(routes.base)/components/health-data",
                Self.adding(extra, to: bodies.healthData, at: ["data", "historicalDataCollection"])
            ),
            .init(.POST, "\(routes.base)/components/informational", Self.adding(extra, to: bodies.information)),
            .init(.POST, "\(routes.base)/components/informational", Self.adding(extra, to: bodies.information, at: ["data", "en-US"])),
            .init(.POST, "\(routes.base)/components/questionnaire", Self.adding(extra, to: bodies.questionnaire)),
            .init(.POST, "\(routes.base)/components/questionnaire", Self.adding(extra, to: bodies.questionnaire, at: ["data"])),
            .init(.POST, "\(routes.base)/components/\(routes.questionnaireID)/schedules", Self.adding(extra, to: bodies.schedule)),
            .init(.PUT, "\(routes.base)/components/health-data/\(routes.healthDataID)", Self.adding(extra, to: bodies.healthData, at: ["data"])),
            .init(.PUT, "\(routes.base)/components/informational/\(routes.informational)", Self.adding(extra, to: bodies.information)),
            .init(
                .PUT,
                "\(routes.base)/components/informational/\(routes.informational)",
                Self.adding(extra, to: bodies.information, at: ["data", "en-US"])
            ),
            .init(
                .PUT,
                "\(routes.base)/components/questionnaire/\(routes.questionnaireID)",
                Self.adding(extra, to: bodies.questionnaire, at: ["data"])
            ),
            .init(.PUT, "\(routes.base)/components/\(routes.informational)/schedules/\(routes.scheduleID)", Self.adding(extra, to: bodies.schedule)),
            .init(.POST, routes.studies, Self.adding(extra, to: bodies.created)),
            .init(.PATCH, routes.base, ["icon": "heart", "customNamespace": true]),
            .init(.PATCH, routes.base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study", "customNamespace": true]]]]),
            .init(.PATCH, routes.base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study"]], "customNamespace": true]]),
            .init(.PATCH, routes.base, ["consent": ["en-US": ["title": "Consent", "content": "Text", "customNamespace": true]]])
        ]
    }

    private static func acceptedRequests(_ routes: DraftRoutes) -> [DraftRequest] {
        let bodies = DraftBodies()
        return [
            .init(.POST, "\(routes.base)/components/health-data", bodies.healthData, status: .created),
            .init(.POST, "\(routes.base)/components/informational", bodies.information, status: .created),
            .init(.POST, "\(routes.base)/components/questionnaire", bodies.questionnaire, status: .created),
            .init(.POST, "\(routes.base)/components/\(routes.questionnaireID)/schedules", bodies.schedule, status: .created),
            .init(.PUT, "\(routes.base)/components/health-data/\(routes.healthDataID)", bodies.healthData, status: .ok),
            .init(.PUT, "\(routes.base)/components/informational/\(routes.informational)", bodies.information, status: .ok),
            .init(.PUT, "\(routes.base)/components/questionnaire/\(routes.questionnaireID)", bodies.questionnaire, status: .ok),
            .init(.PUT, "\(routes.base)/components/\(routes.informational)/schedules/\(routes.scheduleID)", bodies.schedule, status: .ok),
            .init(.POST, routes.studies, bodies.created, status: .created),
            .init(.PATCH, routes.base, ["icon": "heart"], status: .ok),
            .init(.PATCH, routes.base, ["details": ["sourceLanguage": "en-US", "content": ["en-US": ["title": "Study"]]]], status: .ok),
            .init(.PATCH, routes.base, ["consent": ["en-US": ["title": "Consent", "content": "Text"]]], status: .ok)
        ]
    }

    private static func verifyRejectedRequests(
        _ routes: DraftRoutes, studyId: UUID, app: Application, token: String?
    ) async throws {
        let before = try await Self.draftState(studyId: studyId, on: app.db)
        for request in Self.rejectedRequests(routes) {
            let response = try await app.sendRequest(request.method, request.path, beforeRequest: { req in
                req.bearerAuth(token)
                req.headers.replaceOrAdd(name: "If-Match", value: "\"\(before.revision)\"")
                try req.encodeJSONBody(request.body)
            })
            #expect(response.status == request.status, "\(request.method) \(request.path) \(request.body)")
            #expect(response.headers.contentType?.description.hasPrefix("application/problem+json") == true, "\(request.path)")
            #expect(!response.body.string.contains("customNamespace\":true"), "\(request.path)")
        }
        let after = try await Self.draftState(studyId: studyId, on: app.db)
        #expect(after == before)
        #expect(try await Study.query(on: app.db).count() == 1)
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

    private static func draftState(studyId: UUID, on database: any Database) async throws -> DraftState {
        let study = try #require(try await Study.find(studyId, on: database))
        return DraftState(
            revision: study.draftRevision,
            components: try await Component.query(on: database).count(),
            schedules: try await ComponentSchedule.query(on: database).count()
        )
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
            let routes = DraftRoutes(
                base: base,
                studies: "\(apiBasePath)/groups/\(try group.requireId())/studies",
                informational: informational,
                healthDataID: healthDataID,
                questionnaireID: questionnaireID,
                scheduleID: scheduleID
            )
            try await Self.verifyRejectedRequests(routes, studyId: studyId, app: app, token: token)
            for request in Self.acceptedRequests(routes) {
                let revision = try await Self.draftState(studyId: studyId, on: app.db).revision
                let response = try await app.sendRequest(request.method, request.path, beforeRequest: { req in
                    req.bearerAuth(token)
                    req.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"")
                    try req.encodeJSONBody(request.body)
                })
                #expect(response.status == request.status, "\(request.method) \(request.path)")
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
}
