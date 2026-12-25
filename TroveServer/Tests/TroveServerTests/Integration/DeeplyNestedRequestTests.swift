//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import ModelsR4
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


#if os(Linux)
private let isLinux = true
#else
private let isLinux = false
#endif


/// Reading and writing FHIR resources takes stack for every level of nesting, and a request that exhausts the stack of
/// its thread ends the server for everyone. The most deeply nested requests get an ordinary answer.
///
/// The concurrency threads of Apple platforms have a stack of 544 KB and are too small for this; on Linux, where the server
/// runs, they have the default stack size of the system.
@Suite(.enabled(if: isLinux, "Needs the stack size of the threads that serve requests"))
struct DeeplyNestedRequestTests {
    private typealias Fixture = TaskCompletionFixture

    enum Nesting: CaseIterable, Sendable {
        /// Extensions as deep as the FHIR model decodes them.
        case deepestExtensions
        /// One extension more.
        case refusedExtensions
        /// A member that the FHIR model ignores, as deep as Foundation reads JSON.
        case deepestUnknownMember

        private static func nest(_ depth: Int, in resource: Data) throws -> Data {
            let url = "https://extensions.trove.test/nested"
            let nested = (1..<depth).reduce(into: ["url": url, "valueString": "Synthetic"] as [String: Any]) { child, _ in
                child = ["url": url, "extension": [child]]
            }
            var root = try #require(JSONSerialization.jsonObject(with: resource) as? [String: Any])
            if var entries = root["entry"] as? [[String: Any]] {
                var first = try #require(entries.first?["resource"] as? [String: Any])
                first["extension"] = (first["extension"] as? [Any] ?? []) + [nested]
                entries[0]["resource"] = first
                root["entry"] = entries
            } else {
                root["extension"] = (root["extension"] as? [Any] ?? []) + [nested]
            }
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }

        /// The resource with the nested content at its root or in the first entry of a Bundle.
        func applied<Resource: Decodable>(to resource: Data, as type: Resource.Type) throws -> Data {
            guard self != .deepestUnknownMember else {
                // The resource is the first of the 512 levels.
                let member = #""unknown":\#(String(repeating: "[", count: 511))\#(String(repeating: "]", count: 511)),"#
                let bytes = Data("{".utf8) + Data(member.utf8) + resource.drop { $0 != UInt8(ascii: "{") }.dropFirst()
                _ = try JSONDecoder().decode(type, from: bytes)
                return bytes
            }
            var accepted = resource
            var depth = 1
            while let next = try? Self.nest(depth, in: resource), (try? JSONDecoder().decode(type, from: next)) != nil {
                accepted = next
                depth += 1
            }
            try #require(depth > 25)
            return try self == .deepestExtensions ? accepted : Self.nest(depth, in: resource)
        }
    }

    @Test(arguments: Nesting.allCases)
    func taskResponse(nesting: Nesting) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "en-US", on: app)
            let bytes = try nesting.applied(to: Fixture.response(for: session), as: ModelsR4.QuestionnaireResponse.self)
            let answer = try await Fixture.completeHTTP(
                assignment.task.id, session: session, bytes: bytes, bearer: owner, command: UUID(), on: app
            )
            // The official validator, which is replaced here, decides about the content that the FHIR model reads or ignores.
            #expect(answer.status == (nesting == .refusedExtensions ? .unprocessableEntity : .ok))
        }
    }

    /// An event is projected after its validation; the Bundle of several records is read by Grove first.
    @Test(arguments: Nesting.allCases, ["events", "record-bundles"])
    func exchangeBundle(nesting: Nesting, route: String) async throws {
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()
        ) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let url = try #require(Foundation.Bundle.module.url(forResource: "ImmutablePointEvent", withExtension: "json"))
            let bytes = try nesting.applied(to: Data(contentsOf: url), as: ModelsR4.Bundle.self).base64EncodedString()
            let targets: Components.Schemas.EventTargets = fixture.targets.map {
                .init(consentId: $0.consentID.uuidString, outputFullUrls: $0.outputFullURLs)
            }
            let member = Components.Schemas.RecordBundleMember(
                commitment: .init(
                    producerEventIdentifier: .init(system: "https://events.trove.test", value: "synthetic"),
                    payloadSHA256: String(repeating: "0", count: 64),
                    targets: targets
                ),
                entryFullUrls: ["urn:uuid:point"]
            )
            let path = "\(apiBasePath)/participant/sources/\(fixture.source.id)/\(route)"
            let answer = try await app.sendRequest(.POST, path) { request in
                request.bearerAuth(token)
                request.sourceInstallation(fixture.installationID)
                if route == "events" {
                    try request.encodeJSONBody(Components.Schemas.EventSubmission(eventBase64: bytes, targets: targets))
                } else {
                    try request.encodeJSONBody(Components.Schemas.RecordBundleSubmission(bundleBase64: bytes, records: [member]))
                }
            }
            // Grove reads a Bundle with the deepest extensions; the synthetic inventory then does not match it.
            let isRead = route == "record-bundles" && nesting == .deepestExtensions
            #expect(answer.status == (isRead ? .badRequest : .unprocessableEntity))
        }
    }

    @Test(arguments: Nesting.allCases)
    func draftQuestionnaire(nesting: Nesting) async throws {
        try await TestApp.withApp { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: try group.requireId())
            let bytes = try nesting.applied(to: QuestionnaireResponseValidationTests.questionnaire(), as: ModelsR4.Questionnaire.self)
            let publication = try await QuestionnaireValidationService(validator: QuestionnaireWorkerReply.validator())
                .validate(bytes: bytes, evaluationInstant: Date())
            #expect(publication.status == .invalid)
            let component = Component(
                studyId: try study.requireId(),
                data: .questionnaire(.init(questionnaire: String(decoding: bytes, as: UTF8.self))),
                name: "Deeply nested"
            )
            try await component.create(on: app.db)
            let path = "\(apiBasePath)/studies/\(try study.requireId())/components/\(try component.requireId())/scenarios"
            let answer = try await app.sendRequest(.POST, path) { request in
                request.bearerAuth(token)
                try request.encodeJSONBody(Components.Schemas.QuestionnaireScenarioInput(scenarios: [.init(name: "Unanswered", item: [])]))
            }
            // A Questionnaire that cannot be read is a finding of the report.
            #expect(answer.status == .ok)
        }
    }
}
