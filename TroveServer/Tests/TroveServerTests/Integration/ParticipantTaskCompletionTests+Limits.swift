// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import VaporTesting


extension ParticipantTaskCompletionTests {
    private typealias Fixture = TaskCompletionFixture

    /// Every selected option of `drinks` encloses 500 displays, so 250 answers place more items than Grove checks.
    @Test
    func aResponseWithTooManyItemsIsRefused() async throws {
        var resource = try #require(JSONSerialization.jsonObject(with: QuestionnaireResponseValidationTests.questionnaire()) as? [String: Any])
        var items = try #require(resource["item"] as? [[String: Any]])
        // The text and its translation come from the first question.
        let texts = try #require(items.first).filter { ["text", "_text"].contains($0.key) }
        func item(_ linkId: String, _ members: [String: Any]) -> [String: Any] {
            texts.merging(members) { $1 }.merging(["linkId": linkId]) { $1 }
        }
        // The option comes from the fixture's own choice, with its display and translation.
        let options = items.compactMap { ($0["answerOption"] as? [[String: Any]])?.first?["valueCoding"] as? [String: Any] }
        let option = try #require(options.first)
        let coffee = option.compactMapValues { $0 as? String }
        items.append(item("drinks", [
            "type": "choice", "repeats": true, "answerOption": [["valueCoding": option]],
            "item": (0..<500).map { item("detail-\($0)", ["type": "display"]) }
        ]))
        resource["item"] = items
        let bytes = try JSONSerialization.data(withJSONObject: resource, options: [.sortedKeys])
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(
                app: app, researcher: researcher, primaryQuestionnaire: .init(name: "Drinks", bytes: bytes, languages: ["en-US", "de"])
            )
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                var response = try #require(JSONSerialization.jsonObject(with: Fixture.response(for: session)) as? [String: Any])
                let answered = try #require(response["item"] as? [[String: Any]])
                func submission(selections: Int) throws -> Data {
                    response["item"] = answered + [["linkId": "drinks", "answer": Array(repeating: ["valueCoding": coffee], count: selections)]]
                    return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
                }
                let oversized = try submission(selections: 250)
                let check = QuestionnaireResponseValidationService.validateCompletion(
                    questionnaire: bytes, response: oversized, language: session.language
                )
                #expect(check.diagnostics.contains { $0.rule == "enableWhenEvaluation" && $0.path == "QuestionnaireResponse.item" })
                #expect(await Fixture.refuses(.unprocessableContent) {
                    try await Fixture.complete(assignment.task.id, session: session, bytes: oversized, on: app)
                })
                #expect(try await Fixture.count("task_completions", on: app) == 0)
                // The same session still takes a response within the limit.
                _ = try await Fixture.complete(assignment.task.id, session: session, bytes: submission(selections: 1), on: app)
                #expect(try await Fixture.count("task_completions", on: app) == 1)
            }
        }
    }
}
