// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension HostedAuthoringFlowTests {
    /// Four missing German wordings in the same candidate exercise every permitted dispatch.
    private static func incompleteWeekly(
        _ modify: (inout Components.Schemas.AuthoringCandidateInput) throws -> Void = { _ in }
    ) throws -> Fixture {
        var proposal = try AuthoringJobTests.weeklyProposal()
        let bytes = Data(proposal.instrument.data.questionnaire.utf8)
        var form = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var items = try #require(form["item"] as? [[String: Any]])
        for index in items.indices { items[index].removeValue(forKey: "_text") }
        var options = try #require(items[1]["answerOption"] as? [[String: Any]])
        for index in options.indices {
            var coding = try #require(options[index]["valueCoding"] as? [String: Any])
            coding.removeValue(forKey: "_display")
            options[index]["valueCoding"] = coding
        }
        items[1]["answerOption"] = options
        form["item"] = items
        proposal.instrument.data = try .init(questionnaire: String(decoding: JSONSerialization.data(withJSONObject: form), as: UTF8.self))
        proposal.citations.removeAll { $0.language == "de" }
        try modify(&proposal)
        return try fixture(for: proposal)
    }

    private static func fixture(for proposal: Components.Schemas.AuthoringCandidateInput) throws -> Fixture {
        let source = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.docx"))
        return try Fixture(document: .init(bytes: source, format: .docx), proposal: String(decoding: JSONEncoder().encode(proposal), as: UTF8.self))
    }

    private static func sortedQuestionnaire(_ proposal: Components.Schemas.AuthoringCandidateInput) throws -> Data {
        let form = try JSONSerialization.jsonObject(with: Data(proposal.instrument.data.questionnaire.utf8))
        return try JSONSerialization.data(withJSONObject: form, options: .sortedKeys)
    }

    private static func verifyCorrectionLedger(on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT reserved_input, reserved_output, outcome FROM hosted_authoring_attempts ORDER BY reserved_output DESC
            """)
            .all()
        #expect(rows.count == 5)
        for (index, row) in rows.enumerated() {
            #expect(try row.decode(column: "outcome", as: String.self) == "measured")
            #expect(try row.decode(column: "reserved_input", as: Int.self) == 4096 - 100 * index)
            #expect(try row.decode(column: "reserved_output", as: Int.self) == 4096 - 300 * index)
        }
    }

    private static func reopenHostedReview(
        _ app: Application, route: InferenceServingConfiguration.Route, fixture: Fixture, policy: OutboundTransportConfiguration
    ) async throws {
        let group = try #require(route.ownerGroupID)
        try await configureServices(
            for: app,
            storageProvider: InMemoryObjectStorageProvider(),
            validator: QuestionnaireWorkerReply.validator(),
            sourceKeyring: TestApp.sourceKeyring(),
            grantorAuthority: authority(teamID: group)
        )
        let runtime = try await hostedRuntime(fixture.vault, app: app, route: route, policy: policy, reopening: true)
        _ = try await TestApp.configureTransport(for: app, inferenceConnections: runtime)
    }

    private static func checkRepairedCandidate(
        _ job: Components.Schemas.AuthoringJob, target: HostedJobTarget, expected: Components.Schemas.AuthoringCandidateInput
    ) throws {
        let translations = expected.citations.filter { $0.language == "de" }
        let candidate = try #require(job.candidate?.proposal)
        #expect(job.id == target.jobID)
        #expect(job.appliedRevision == nil)
        #expect(candidate.scenarios == expected.scenarios)
        #expect(candidate.citations == expected.citations.filter { $0.language != "de" } + translations)
        #expect(try Self.sortedQuestionnaire(candidate) == Self.sortedQuestionnaire(expected))
        #expect(UUID(uuidString: job.baseRevision) == target.revision)
        #expect(job.reviewSHA256 != nil)
    }

    @Test
    func fourCitedCorrectionsShareTheOriginalJobBudget() async throws {
        let fixture = try Self.incompleteWeekly()
        let expected = try AuthoringJobTests.weeklyProposal()
        let translations = expected.citations.filter { $0.language == "de" }
        let group = UUID()
        let extractor = AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) }
        try await HostedAuthoringLoopback.withProvider(configure: { provider in
            provider.post("v1", "responses") { request -> Response in
                let round = await fixture.vault.sends
                await fixture.vault.countSend()
                let body = Data(buffer: try #require(request.body.data))
                let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(envelope["max_output_tokens"] as? Int == 4096 - 300 * round)
                var text = fixture.proposal
                if round > 0 {
                    let citation = try #require(translations.dropFirst(round - 1).first)
                    text = try String(decoding: JSONEncoder().encode(["location": citation.location, "quote": citation.quote]), as: UTF8.self)
                }
                let encoded = try String(decoding: JSONEncoder().encode(text), as: UTF8.self)
                let events = TerminalCounters.complete.events(proposal: encoded)
                return Response(headers: ["Content-Type": "text/event-stream"], body: .init(string: events))
            }
        }) { _, endpoint, policy in
            let route = Self.route(endpoint: endpoint, ownerGroupID: group)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority(teamID: group),
                authoringExtractor: extractor,
                inferenceConnections: { try await Self.hostedRuntime(fixture.vault, app: $0, route: route, policy: policy) }
            ) { app, token in
                let target = try await Self.hostedTarget(fixture, route: route, app: app, token: token)
                let request = target.hostedRequest()
                let response = try await request.send(on: app, token: token)
                try #require(response.status == .ok)
                let job = try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: response.body))
                try Self.checkRepairedCandidate(job, target: target, expected: expected)
                try await TestDatabase.withRestartedApplication(app) { reopened in
                    try await Self.reopenHostedReview(reopened, route: route, fixture: fixture, policy: policy)
                    _ = try await request.send(on: reopened, token: token)
                    let fresh = try await target.hostedRequest().send(on: reopened, token: token)
                    #expect(fresh.status == .tooManyRequests)
                    #expect(await fixture.vault.sends == 5)
                    try await Self.verifyCorrectionLedger(on: reopened.db)
                }
            }
        }
    }
}

extension HostedAuthoringFlowTests {
    enum Interruption: CaseIterable, Sendable {
        case cancel, staleRevision, uncertainUsage, exhausted, insufficientInput, unusableCorrection, invalidScenario, tooManyFindings

        func fixture() throws -> Fixture {
            try HostedAuthoringFlowTests.incompleteWeekly { proposal in
                if self == .invalidScenario {
                    proposal.scenarios[0].response = proposal.scenarios[0].response.replacingOccurrences(
                        of: #""resourceType":"QuestionnaireResponse""#, with: #""resourceType":"Observation""#
                    )
                    let bytes = Data(proposal.instrument.data.questionnaire.utf8)
                    let behavior = try AuthoringBehaviorReview.evaluate(proposal.scenarios, questionnaire: bytes)
                    #expect(behavior == [true, true])
                } else if self == .tooManyFindings {
                    let questionnaire = proposal.instrument.data.questionnaire.replacingOccurrences(
                        of: #""resourceType":"Questionnaire""#, with: #""resourceType":"Questionnaire","purpose":"Weekly review""#
                    )
                    proposal.instrument.data = .init(questionnaire: questionnaire)
                }
            }
        }

        func apply(to target: HostedJobTarget, app: Application, token: String?) async throws {
            if self == .cancel {
                let cancel = AuthRouteRequest(.POST, "\(target.item)/cancel")
                #expect(try await cancel.send(on: app, token: token).status == .ok)
            } else if self == .staleRevision {
                let study = try #require(try await Study.find(target.studyID, on: app.db))
                study.draftRevision = UUID()
                try await study.update(on: app.db)
            }
        }

        func events(for text: String) -> String {
            let counters: TerminalCounters = self == .uncertainUsage ? .missingInput : .complete
            let result = counters.events(proposal: text)
            if self == .insufficientInput {
                return result.replacingOccurrences(of: #""input_tokens":100"#, with: #""input_tokens":4000"#)
            }
            guard self == .exhausted else {
                return result
            }
            return result.replacingOccurrences(of: #""output_tokens":300"#, with: #""output_tokens":4096"#)
        }
    }

    @Test(arguments: Interruption.allCases)
    func stoppedJobCannotDispatchCorrection(_ interruption: Interruption) async throws {
        let fixture = try interruption.fixture()
        let group = UUID()
        let interrupt = Mutex<(@Sendable () async throws -> Void)?>(nil)
        defer { interrupt.withLock { $0 = nil } }
        try await HostedAuthoringLoopback.withProvider(configure: { provider in
            provider.post("v1", "responses") { _ -> Response in
                await fixture.vault.countSend()
                let hook = interrupt.withLock { $0 }
                try await hook?()
                let encoded = try String(decoding: JSONEncoder().encode(fixture.proposal), as: UTF8.self)
                let events = interruption.events(for: encoded)
                return Response(headers: ["Content-Type": "text/event-stream"], body: .init(string: events))
            }
        }) { _, endpoint, policy in
            let route = Self.route(endpoint: endpoint, ownerGroupID: group)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority(teamID: group),
                authoringExtractor: AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) },
                inferenceConnections: { try await Self.hostedRuntime(fixture.vault, app: $0, route: route, policy: policy) }
            ) { app, token in
                let target = try await Self.hostedTarget(fixture, route: route, app: app, token: token)
                interrupt.withLock { $0 = { try await interruption.apply(to: target, app: app, token: token) } }
                let request = target.hostedRequest()
                let response = try await request.send(on: app, token: token)
                if interruption == .tooManyFindings {
                    #expect(response.status == .tooManyRequests)
                } else {
                    #expect(response.status != .ok)
                }
                try await TestDatabase.withRestartedApplication(app) { reopened in
                    try await Self.reopenHostedReview(reopened, route: route, fixture: fixture, policy: policy)
                    _ = try await request.send(on: reopened, token: token)
                    _ = try await target.hostedRequest().send(on: reopened, token: token)
                    #expect(await fixture.vault.sends == (interruption == .unusableCorrection ? 2 : 1))
                    let jobID = try #require(UUID(uuidString: target.jobID))
                    let job = try #require(try await AuthoringJobRecord.find(jobID, on: reopened.db))
                    #expect(job.candidate == nil)
                    if interruption == .invalidScenario || interruption == .tooManyFindings {
                        try await Self.verifyRequestChain(on: reopened.db, first: nil, expectedCount: 1)
                    }
                    #expect(job.appliedRevision == nil)
                }
            }
        }
    }

    @Test
    func invalidAdministrationLanguageCannotBecomeACorrectionTarget() throws {
        var draft = try AuthoringJobTests.weeklyProposal()
        draft.instrument.administrationLanguages = ["en", "../de"]
        #expect(throws: HostedAuthoringInference.Rejection.invalidProposal) {
            try HostedAuthoringCorrection.next(for: draft, passages: AuthoringJobTests.passages())
        }
    }
}

extension HostedAuthoringFlowTests {
    enum MetadataRepair: String, CaseIterable, Sendable {
        case title = "Questionnaire.title"
        case prefix = "Questionnaire.item[0].prefix"
        case unit = "Questionnaire.useContext[0].valueQuantity.unit"

        var quote: String {
            switch self {
            case .title: "Wöchentliche Café-Abfrage"
            case .prefix: "Frage 1."
            case .unit: "Woche"
            }
        }

        func proposal() throws -> Components.Schemas.AuthoringCandidateInput {
            var draft = try AuthoringJobTests.weeklyProposal()
            let bytes = Data(draft.instrument.data.questionnaire.utf8)
            var form = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            switch self {
            case .title:
                form.removeValue(forKey: "_title")
            case .prefix:
                var items = try #require(form["item"] as? [[String: Any]])
                items[0]["prefix"] = "Question 1."
                items[0].removeValue(forKey: "_prefix")
                form["item"] = items
            case .unit:
                form["useContext"] = [
                    [
                        "code": ["system": "http://terminology.hl7.org/CodeSystem/usage-context-type", "code": "age"],
                        "valueQuantity": ["value": 1, "unit": "week", "system": "http://unitsofmeasure.org", "code": "wk"]
                    ]
                ]
            }
            draft.instrument.data = try .init(questionnaire: String(decoding: JSONSerialization.data(withJSONObject: form), as: UTF8.self))
            return draft
        }
    }

    private static func verifyRequestChain(on database: any Database, first: UUID?, expectedCount: Int) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT request_id, audit_id, outcome FROM hosted_authoring_attempts ORDER BY reserved_output DESC
            """)
            .all()
        try #require(rows.count == expectedCount)
        for row in rows {
            #expect(try row.decode(column: "outcome", as: String.self) == "measured")
        }
        if let first {
            #expect(try rows[0].decode(column: "request_id", as: UUID.self) == first)
            #expect(try rows[1].decode(column: "request_id", as: UUID.self) == rows[0].decode(column: "audit_id", as: UUID.self))
        }
    }

    private static func reloadCandidate(
        _ target: HostedJobTarget, app: Application, token: String?
    ) async throws -> Components.Schemas.AuthoringJob {
        let response = try await AuthRouteRequest(.GET, target.item).send(on: app, token: token)
        try #require(response.status == .ok)
        return try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: response.body))
    }

    @Test(arguments: MetadataRepair.allCases)
    func singleMetadataCorrectionRetainsCitationAndRequestChainAfterRestart(_ field: MetadataRepair) async throws {
        let draft = try field.proposal()
        let fixture = try Self.fixture(for: draft)
        let group = UUID()
        let location = "metadata-passage"
        let extractor = AuthoringExtractor { _, _ in
            .synthetic(try AuthoringJobTests.passages() + [.init(location: location, text: field.quote)])
        }
        try await HostedAuthoringLoopback.withProvider(configure: { provider in
            provider.post("v1", "responses") { _ -> Response in
                let round = await fixture.vault.sends
                await fixture.vault.countSend()
                let reply = try JSONEncoder().encode(["location": location, "quote": field.quote])
                let text = round == 0 ? fixture.proposal : String(decoding: reply, as: UTF8.self)
                let encoded = try String(decoding: JSONEncoder().encode(text), as: UTF8.self)
                let events = TerminalCounters.complete.events(proposal: encoded)
                return Response(headers: ["Content-Type": "text/event-stream"], body: .init(string: events))
            }
        }) { _, endpoint, policy in
            let route = Self.route(endpoint: endpoint, ownerGroupID: group)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority(teamID: group),
                authoringExtractor: extractor,
                inferenceConnections: { try await Self.hostedRuntime(fixture.vault, app: $0, route: route, policy: policy) }
            ) { app, token in
                let target = try await Self.hostedTarget(fixture, route: route, app: app, token: token)
                let requestID = UUID()
                let body = Components.Schemas.HostedAuthoringCandidateInput(
                    requestId: requestID.uuidString, connectionId: target.connectionID, componentId: target.componentID.uuidString
                )
                let request = AuthRouteRequest(.POST, "\(target.item)/hosted-candidate", body: body, ifMatch: target.revision)
                let response = try await request.send(on: app, token: token)
                try #require(response.status == .ok)
                let job = try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: response.body))
                try await TestDatabase.withRestartedApplication(app) { reopened in
                    try await Self.reopenHostedReview(reopened, route: route, fixture: fixture, policy: policy)
                    _ = try await request.send(on: reopened, token: token)
                    let persisted = try await Self.reloadCandidate(target, app: reopened, token: token)
                    #expect(persisted == job)
                    #expect(persisted.candidate?.proposal.citations == draft.citations + [
                        .init(path: field.rawValue, language: "de", location: location, quote: field.quote)
                    ])
                    #expect(persisted.candidate?.validation == .valid)
                    #expect(persisted.appliedRevision == nil)
                    #expect(await fixture.vault.sends == 2)
                    try await Self.verifyRequestChain(on: reopened.db, first: requestID, expectedCount: 2)
                }
            }
        }
    }
}
