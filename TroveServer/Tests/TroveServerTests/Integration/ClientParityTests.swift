//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// The web client and the CLI call one API: the same commands return the same results, fields and denials,
/// and the audit records the verified actor and client with server-owned correlation. The server reads no correlation,
/// initiator or revision header; the only client-supplied authority input, a delegation ID, is refused from both clients.
struct ClientParityTests {
    private struct Client {
        let id: String
        let sessionID: String?
    }

    private struct Outcome: Equatable, CustomStringConvertible {
        let step: String
        let status: UInt
        let body: String

        var description: String { "\(step) \(status) \(body)" }
    }

    private enum RequestBody {
        case none
        case json([String: Any])
    }

    private struct Request {
        let step: String
        let method: HTTPMethod
        let path: String
        let bearer: String
        var revision: UUID?
        var body: RequestBody = .none
        var delegation: UUID?
    }

    private static let groups = ["/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator", "/Test Group/audit-reader"]
    private static let claimedCorrelation = UUID()

    private static func run(study: Study, token: String, outsider: String, app: Application) async throws -> [Outcome] {
        let studyID = try study.requireId()
        let path = "\(apiBasePath)/studies/\(studyID)"
        var outcomes: [Outcome] = []
        func send(_ input: Request) async throws -> TestingHTTPResponse {
            let response = try await app.sendRequest(input.method, input.path, beforeRequest: { request in
                request.bearerAuth(input.bearer)
                if let delegation = input.delegation { request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: delegation.uuidString) }
                request.headers.replaceOrAdd(name: "X-Correlation-ID", value: Self.claimedCorrelation.uuidString)
                request.headers.replaceOrAdd(name: "X-Initiator-Subject", value: "forged-initiator")
                request.headers.replaceOrAdd(name: "X-Application-Revision", value: "forged-revision")
                if let revision = input.revision { request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision)\"") }
                if case .json(let body) = input.body { try request.encodeJSONBody(body) }
            })
            outcomes.append(.init(step: input.step, status: response.status.code, body: try Self.normalized(response.body.string)))
            return response
        }

        func update(_ step: String, bearer: String, revision: UUID, delegation: UUID? = nil) async throws -> TestingHTTPResponse {
            let body = RequestBody.json(["receivesDeviceUnitIdentifiers": true])
            var request = Request(step: step, method: .PATCH, path: path, bearer: bearer, revision: revision, body: body)
            request.delegation = delegation
            return try await send(request)
        }

        _ = try await send(.init(step: "read", method: .GET, path: path, bearer: token))
        _ = try await update("claimed delegation", bearer: token, revision: study.draftRevision, delegation: UUID())
        _ = try await update("stale update", bearer: token, revision: UUID())
        _ = try await update("outsider update", bearer: outsider, revision: study.draftRevision)
        let updated = try await update("update", bearer: token, revision: study.draftRevision)
        #expect(try updated.content.decode(Components.Schemas.StudyResponse.self).receivesDeviceUnitIdentifiers)
        try await StudyFixtures.approveAdministrationLanguages(studyID: studyID, on: app.db)
        let approved = try #require(try await Study.find(studyID, on: app.db)).draftRevision
        let validation = try await send(.init(step: "validate", method: .POST, path: "\(path)/draft/validations", bearer: token, revision: approved))
        let report = try validation.content.decode(Components.Schemas.StudyDraftValidation.self)
        let candidate = try #require(report.candidate)
        let draft = try #require(UUID(uuidString: report.draftRevision))
        func publish(_ step: String, bearer: String, candidateID: String) async throws {
            let body = RequestBody.json(["validationId": candidateID])
            _ = try await send(.init(step: step, method: .POST, path: "\(path)/publish", bearer: bearer, revision: draft, body: body))
        }
        try await publish("unknown candidate", bearer: token, candidateID: UUID().uuidString)
        try await publish("outsider publish", bearer: outsider, candidateID: candidate.id)
        try await publish("publish", bearer: token, candidateID: candidate.id)
        return outcomes
    }

    private static func audit(study: UUID, token: String, app: Application) async throws -> [Components.Schemas.StudyAuditRecord] {
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/audit-events?limit=100", beforeRequest: { $0.bearerAuth(token) })
        try #require(response.status == .ok)
        let page = try response.content.decode(Components.Schemas.StudyAuditPage.self)
        #expect(page.nextBefore == nil)
        return page.records.reversed()
    }

    /// Replaces identifiers, instants and digests that differ between two equal studies.
    private static func normalized(_ body: String) throws -> String {
        guard !body.isEmpty else {
            return ""
        }
        let object = try JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed])
        let data = try JSONSerialization.data(withJSONObject: Self.replacingVariableValues(object), options: [.sortedKeys, .fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
    }

    private static func replacingVariableValues(_ value: Any) -> Any {
        switch value {
        case let object as [String: Any]:
            return object.mapValues(replacingVariableValues)
        case let array as [Any]:
            return array.map(replacingVariableValues)
        case let string as String:
            if string.range(of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#, options: .regularExpression) != nil {
                return string.replacingOccurrences(
                    of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#, with: "<uuid>", options: .regularExpression
                )
            }
            if string.range(of: #"^\d{4}-\d{2}-\d{2}T"#, options: .regularExpression) != nil {
                return "<instant>"
            }
            if string.range(of: #"[0-9a-f]{64}"#, options: .regularExpression) != nil {
                return string.replacingOccurrences(of: #"[0-9a-f]{64}"#, with: "<sha256>", options: .regularExpression)
            }
            return string
        default:
            return value
        }
    }

    private static func verifyOutcomes(_ outcomes: [[Outcome]]) {
        let expectedSteps = [
            "read", "claimed delegation", "stale update", "outsider update", "update", "validate",
            "unknown candidate", "outsider publish", "publish"
        ]
        #expect(outcomes[0].map(\.step) == expectedSteps)
        #expect(outcomes[0] == outcomes[1])
        #expect(outcomes[0].map(\.status) == [200, 403, 412, 403, 200, 201, 404, 403, 201])
    }

    private static func verifyAudits(_ audits: [[Components.Schemas.StudyAuditRecord]]) {
        let actions = audits.map { $0.map(\.action.rawValue).sorted() }
        #expect(actions[0] == actions[1])
        for action in ["study.draft.edited", "study.draft.validated", "study.published"] {
            #expect(actions[0].contains(action), "\(action)")
        }
        for (records, client) in zip(audits, ["trove-web", "trove-cli"]) {
            for record in records {
                #expect(record.actor == .init(issuer: TestApp.researcherIssuer, subject: "researcher"), "\(record.action)")
                #expect(record.initiator == nil && record.delegationId == nil, "\(record.action)")
                #expect(record.executingClientId == client, "\(record.action)")
                #expect(record.applicationRevision == "test-revision", "\(record.action)")
                #expect(record.correlationId != Self.claimedCorrelation.uuidString.lowercased(), "\(record.action)")
                #expect(record.correlationId.uppercased() != Self.claimedCorrelation.uuidString, "\(record.action)")
            }
        }
        #expect(Set(audits[0].map(\.correlationId)).isDisjoint(with: audits[1].map(\.correlationId)))
    }

    @Test
    func serverGivesWebAndCLIClientIdentitiesIdenticalResultsDenialsAndAuditFields() async throws {
        let app = try await TestApp.makeApplication()
        do {
            let authority = GrantorAuthorityProvider { actor in
                .init(
                    issuer: actor.issuer,
                    subject: actor.subject,
                    enabled: true,
                    roles: [TestApp.researcherRole],
                    groups: actor.subject == "researcher" ? Self.groups : ["/Other Group/admin"]
                )
            }
            let validator = FHIRValidationClient(expectedIdentity: "sha256:" + String(repeating: "a", count: 64)) { _, _ in
                Issue.record("These studies contain no questionnaires; unexpected resources must not skip validation")
                return (503, Data())
            }
            let keys = try await TestApp.configureTesting(app, validator: validator, grantorAuthority: authority)
            let group = try await GroupFixtures.createGroup(on: app.db)
            var outcomes: [[Outcome]] = []
            var audits: [[Components.Schemas.StudyAuditRecord]] = []
            for client in [Client(id: "trove-web", sessionID: UUID().uuidString), Client(id: "trove-cli", sessionID: nil)] {
                let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
                let token = try await TestApp.signToken(
                    keys: keys,
                    subject: "researcher",
                    roles: [TestApp.researcherRole],
                    groups: Self.groups,
                    clientID: client.id,
                    sessionID: client.sessionID
                )
                let outsider = try await TestApp.signToken(
                    keys: keys,
                    subject: "outsider",
                    roles: [TestApp.researcherRole],
                    groups: ["/Other Group/admin"],
                    clientID: client.id,
                    sessionID: client.sessionID
                )
                outcomes.append(try await Self.run(study: study, token: token, outsider: outsider, app: app))
                audits.append(try await Self.audit(study: study.requireId(), token: token, app: app))
            }

            Self.verifyOutcomes(outcomes)
            Self.verifyAudits(audits)
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }
}
