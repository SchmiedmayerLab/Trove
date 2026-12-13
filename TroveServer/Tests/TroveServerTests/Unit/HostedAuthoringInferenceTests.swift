// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveLLM
import Testing
import TroveAPIServer
@testable import TroveServer


struct HostedAuthoringInferenceTests {
    private struct SensitiveProviderError: Error {}

    private enum BudgetError: Error {
        case denied
        case settlementUnavailable
    }

    private actor DispatchAuthority {
        private var allowed = true
        private(set) var reserved = 0
        private(set) var released = 0
        private(set) var accounted: LLMTokenUsage?

        func reserve() { reserved += 1 }
        func release() { released += 1 }
        func settle(_ usage: LLMTokenUsage) { accounted = usage }
        func revoke() { allowed = false }
        func check() throws {
            guard allowed else { throw BudgetError.denied }
        }
    }

    private final class Session: LLMGenerationSession {
        @MainActor var state: LLMState = .ready
        @MainActor var context: LLMContext = []
        @MainActor private(set) var dispatches = 0
        let events: [LLMGenerationEvent]
        let fails: Bool

        init(events: [LLMGenerationEvent], fails: Bool) {
            self.events = events
            self.fails = fails
        }

        func generateEvents() async throws -> AsyncThrowingStream<LLMGenerationEvent, any Error> {
            await MainActor.run { dispatches += 1 }
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish(throwing: fails ? SensitiveProviderError() : nil)
            }
        }

        func generate() async throws -> AsyncThrowingStream<String, any Error> {
            Issue.record("The text-only API omits terminal and usage evidence")
            throw SensitiveProviderError()
        }

        func cancel() {}
    }

    private let passage = Components.Schemas.AuthoringPassage(location: "p1", text: "Sleep well?")
    private let document = HostedAuthoringInference.Document(bytes: Data([0, 1, 255]), format: .pdf)
    private let usage = LLMTokenUsage(inputTokens: 100, outputTokens: 80)
    private let component = UUID()
    private let modelJSON = #"""
        {
          "componentId": "forged",
          "usage": {"inputTokens": 0, "outputTokens": 0},
          "instrument": {"name": "Sleep", "data": {
            "questionnaire": "{\"resourceType\":\"Questionnaire\",\"language\":\"en\",\"item\":[{\"linkId\":\"sleep\",\"text\":\"Sleep well?\"}]}"
          }},
          "citations": [{"linkId":"sleep","language":"en","location":"p1","quote":"Sleep well?"}],
          "unresolved": [],
          "scenarios": [{"name":"Example","response":"{}","expected":[{"path":"sleep","instance":[],"state":"enabled"}]}]
        }
        """#

    private func generation(
        text: String, usage: LLMTokenUsage, status: LLMGenerationStatus = .completed, terminal: Bool = true, attempt: Int = 1
    ) -> [LLMGenerationEvent] {
        var request = LLMRequestResult(request: 1, attempt: attempt, status: status)
        request.usage = usage
        request.terminalUsage = terminal ? usage : nil
        var events: [LLMGenerationEvent] = [.textDelta(text), .requestFinished(request)]
        if terminal { events.append(.finished(.init(status: status, attempts: attempt, usage: usage))) }
        return events
    }

    private func adapter(
        _ events: [LLMGenerationEvent], inputBytes: Int = 4096, outputBytes: Int = 4096, fails: Bool = false
    ) -> HostedAuthoringInference {
        .init(budget: .init(inputBytes: inputBytes, outputBytes: outputBytes, inputTokens: 150, outputTokens: 100)) { outputLimit in
            #expect(outputLimit == 100)
            return Session(events: events, fails: fails)
        }
    }

    @Test
    func admitsCitedProposalUsingOnlyTransportUsageAndCallerTarget() async throws {
        let session = Session(events: generation(text: modelJSON, usage: usage), fails: false)
        let inference = HostedAuthoringInference(
            budget: .init(inputBytes: 4_194_304, outputBytes: 4096, inputTokens: 150, outputTokens: 100)
        ) { _ in session }
        let proposal = try await inference.propose(
            passages: [passage],
            document: document,
            componentID: component,
            accounting: .init(
                reserve: { _, bytes in
                    #expect(bytes >= document.inlineByteCount + passage.text.utf8.count)
                    #expect(await session.context.isEmpty)
                },
                releaseUnattempted: { Issue.record("Unexpected reservation release") },
                reconcile: { #expect($0.counts == usage && $0.isFinal) }
            ),
            authorize: {}
        )
        let context = await session.context
        #expect(context.count == 3)
        #expect(context.last?.role == .user)
        let encodedContext = try JSONEncoder().encode(context)
        let entities = try #require(JSONSerialization.jsonObject(with: encodedContext) as? [[String: Any]])
        let attachment = try #require(entities.last?["_fileContent"] as? [String: Any])
        #expect(attachment["filename"] as? String == "source.pdf")
        #expect(attachment["contentType"] as? String == "application/pdf")
        #expect(attachment["base64Data"] as? String == "AAH/")
        #expect(attachment["url"] == nil)
        #expect(try JSONDecoder().decode([HostedAuthoringInference.Passage].self, from: Data(context[1].content.utf8)) == [passage])
        #expect(proposal.componentId == component.uuidString)
        #expect(proposal.citations.first?.quote == passage.text)
    }

    @Test
    func rejectsOverBudgetInputBeforeReservationOrSessionCreation() async {
        let inference = HostedAuthoringInference(
            budget: .init(inputBytes: 1, outputBytes: 4096, inputTokens: 150, outputTokens: 100)
        ) { _ in
            Issue.record("An oversized request must not create a session")
            throw SensitiveProviderError()
        }
        await #expect(throws: HostedAuthoringInference.Rejection.passageLimit) {
            try await inference.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in Issue.record("An oversized request must not reserve a budget") },
                    releaseUnattempted: { Issue.record("Unexpected reservation release") },
                    reconcile: { _ in Issue.record("No attempt was made") }
                ),
                authorize: {}
            )
        }
    }

    @Test
    func rejectsLargeInlineDocumentBeforeReservation() async {
        let inference = HostedAuthoringInference(
            budget: .init(inputBytes: 4_096, outputBytes: 4_096, inputTokens: 150, outputTokens: 100)
        ) { _ in
            Issue.record("An oversized attachment must not create a session")
            throw SensitiveProviderError()
        }
        let document = HostedAuthoringInference.Document(bytes: Data(repeating: 0, count: 3_300), format: .docx)
        await #expect(throws: HostedAuthoringInference.Rejection.passageLimit) {
            try await inference.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in Issue.record("An oversized attachment must not reserve a budget") },
                    releaseUnattempted: { Issue.record("Unexpected reservation release") },
                    reconcile: { _ in Issue.record("No attempt was made") }
                ),
                authorize: {}
            )
        }
    }

    @Test
    func reservationDenialPreventsSessionAndSettlementFailureBlocksProposal() async {
        let denied = HostedAuthoringInference(
            budget: .init(inputBytes: 4096, outputBytes: 4096, inputTokens: 150, outputTokens: 100)
        ) { _ in
            Issue.record("A denied reservation must not create a session")
            throw SensitiveProviderError()
        }
        await #expect(throws: BudgetError.denied) {
            try await denied.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in throw BudgetError.denied },
                    releaseUnattempted: { Issue.record("Unexpected reservation release") },
                    reconcile: { _ in Issue.record("No attempt was made") }
                ),
                authorize: {}
            )
        }

        let inference = adapter(generation(text: modelJSON, usage: usage))
        await #expect(throws: BudgetError.settlementUnavailable) {
            try await inference.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in },
                    releaseUnattempted: { Issue.record("Unexpected reservation release") },
                    reconcile: { _ in throw BudgetError.settlementUnavailable }
                ),
                authorize: {}
            )
        }
    }

    @Test
    func sanitizesProviderFailureAndReconcilesReportedUsage() async {
        let overrun = LLMTokenUsage(inputTokens: 151, outputTokens: 80)
        let events = generation(text: modelJSON, usage: overrun, status: .failed)
        await rejects(adapter(events, fails: true), as: .providerFailure, reported: overrun)
    }

    @Test
    func rejectsTruncationEvenWhenBufferedJSONIsValid() async {
        let events = generation(text: modelJSON, usage: usage, status: .incomplete)
        await rejects(adapter(events), as: .incomplete, reported: usage)
    }

    @Test
    func rejectsAbsentTerminalAndExtraAttempt() async {
        await rejects(adapter(generation(text: modelJSON, usage: usage, terminal: false)), as: .providerFailure, reported: .init())
        await rejects(adapter(generation(text: modelJSON, usage: usage, attempt: 2)), as: .providerFailure, reported: .init())
    }

    @Test
    func rejectsUnknownUsageAndTokenOverrun() async {
        let missing = LLMTokenUsage(outputTokens: 0)
        await rejects(adapter(generation(text: modelJSON, usage: missing)), as: .uncertainUsage, reported: .init())
        let overspent = LLMTokenUsage(inputTokens: 151, outputTokens: 1)
        await rejects(adapter(generation(text: modelJSON, usage: overspent, terminal: false)), as: .providerFailure, reported: overspent)
        await rejects(adapter(generation(text: modelJSON, usage: overspent)), as: .tokenLimit, reported: overspent)
    }
}


extension HostedAuthoringInferenceTests {
    /// A reply with members the proposal does not use yields the same proposal, so they do not cost a paid attempt.
    /// A missing or wrongly typed member still rejects the reply.
    @Test
    func additionalReplyMembersYieldTheSameProposal() async throws {
        let additions = [
            (#""instrument": {"name": "Sleep", "data": {"#, #""instrument": {"name": "Sleep", "description": "x", "data": {"note": "x", "#),
            (#""quote":"Sleep well?"}"#, #""quote":"Sleep well?","confidence":0.9}"#),
            (#"{"name":"Example","#, #"{"name":"Example","notes":"x","#),
            (#""state":"enabled"}"#, #""state":"enabled","reason":"x"}"#)
        ]
        var extended = modelJSON
        for (original, replacement) in additions {
            #expect(extended.contains(original))
            extended = extended.replacingOccurrences(of: original, with: replacement)
        }
        let plain = try await proposal(from: modelJSON)
        #expect(try await proposal(from: extended) == plain)

        // Every mapped member reaches the proposal: administration languages, an option citation and an instance.
        let complete = modelJSON
            .replacingOccurrences(of: #""data": {"#, with: #""administrationLanguages": ["en"], "data": {"#)
            .replacingOccurrences(
                of: #"\"text\":\"Sleep well?\"}"#,
                with: #"\"text\":\"Sleep well?\",\"answerOption\":[{\"valueString\":\"Sleep well?\"}]}"#
            )
            .replacingOccurrences(
                of: #""quote":"Sleep well?"}]"#,
                with: #""quote":"Sleep well?"},{"linkId":"sleep","option":"Sleep well?","language":"en","location":"p1","quote":"Sleep well?"}]"#
            )
            .replacingOccurrences(of: #""instance":[]"#, with: #""instance":[{"path":"sleep","index":0}]"#)
        let completeExtended = complete
            .replacingOccurrences(of: #""index":0}]"#, with: #""index":0,"note":"x"}]"#)
        #expect(completeExtended != complete)
        let full = try await proposal(from: complete)
        #expect(full.instrument.administrationLanguages == ["en"])
        #expect(full.citations.last?.option == "Sleep well?")
        #expect(full.scenarios.first?.expected.first?.instance.map(\.path) == ["sleep"])
        #expect(full.scenarios.first?.expected.first?.instance.map(\.index) == [0])
        #expect(try await proposal(from: completeExtended) == full)

        let broken = [
            modelJSON.replacingOccurrences(of: #""name": "Sleep", "#, with: ""),
            modelJSON.replacingOccurrences(of: #""questionnaire": ""#, with: #""questionnaire": 1, "ignored": ""#),
            modelJSON.replacingOccurrences(of: #""state":"enabled""#, with: #""state":"visible""#),
            modelJSON.replacingOccurrences(of: #""quote":"Sleep well?""#, with: #""quote":7"#)
        ]
        for text in broken {
            #expect(text != modelJSON)
            await rejects(adapter(generation(text: text, usage: usage)), as: .invalidProposal, reported: usage)
        }
    }

    private func proposal(from text: String) async throws -> HostedAuthoringInference.Proposal {
        try await adapter(generation(text: text, usage: usage)).propose(
            passages: [passage],
            document: document,
            componentID: component,
            accounting: .init(reserve: { _, _ in }, releaseUnattempted: {}, reconcile: { _ in }),
            authorize: {}
        )
    }

    @Test
    func rejectsOversizedAndUncitedOutput() async {
        await rejects(adapter(generation(text: modelJSON, usage: usage), outputBytes: 8), as: .outputLimit, reported: usage)
        let overrun = LLMTokenUsage(inputTokens: 210, outputTokens: 120)
        let interrupted = generation(text: modelJSON, usage: overrun, terminal: false)
        await rejects(adapter(interrupted, outputBytes: 8), as: .outputLimit, reported: overrun)
        var disagrees = generation(text: modelJSON, usage: usage, terminal: false)
        disagrees.append(.finished(.init(status: .completed, attempts: 1, usage: overrun)))
        await rejects(adapter(disagrees, outputBytes: 8), as: .outputLimit, reported: overrun)
        let uncited = modelJSON.replacingOccurrences(of: #""location":"p1""#, with: #""location":"unknown""#)
        await rejects(adapter(generation(text: uncited, usage: usage)), as: .invalidProposal, reported: usage)
    }

    private func rejects(
        _ inference: HostedAuthoringInference, as error: HostedAuthoringInference.Rejection, reported: LLMTokenUsage
    ) async {
        let authority = DispatchAuthority()
        await #expect(throws: error) {
            try await inference.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in },
                    releaseUnattempted: { Issue.record("Unexpected reservation release") },
                    reconcile: { receipt in
                        if error == .providerFailure || error == .cancelled || error == .uncertainUsage { #expect(!receipt.isFinal) }
                        await authority.settle(receipt.counts)
                    }
                ),
                authorize: {}
            )
        }
        #expect(await authority.accounted == reported)
    }
}


extension HostedAuthoringInferenceTests {
    private func generation(usage: LLMTokenUsage, terminalUsage: LLMTokenUsage) -> [LLMGenerationEvent] {
        var request = LLMRequestResult(request: 1, attempt: 1, status: .completed)
        request.usage = usage
        request.terminalUsage = terminalUsage
        return [.textDelta(modelJSON), .requestFinished(request), .finished(.init(status: .completed, attempts: 1, usage: usage))]
    }

    @Test
    func settlesOnlyFromTerminalCounters() async throws {
        let partial = generation(usage: usage, terminalUsage: .init(outputTokens: usage.outputTokens))
        await rejects(adapter(partial), as: .uncertainUsage, reported: .init())

        let terminal = LLMTokenUsage(inputTokens: 90, outputTokens: 70)
        let authority = DispatchAuthority()
        _ = try await adapter(generation(usage: usage, terminalUsage: terminal)).propose(
            passages: [passage],
            document: document,
            componentID: component,
            accounting: .init(
                reserve: { _, _ in },
                releaseUnattempted: { Issue.record("Unexpected reservation release") },
                reconcile: { receipt in
                    #expect(receipt.isFinal)
                    await authority.settle(receipt.counts)
                }
            ),
            authorize: {}
        )
        #expect(await authority.accounted == terminal)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func revocationOrCancellationDuringSessionSetupReleasesWithoutDispatch(cancel: Bool) async throws {
        let setup = AsyncStream<Void>.makeStream()
        let finishSetup = AsyncStream<Void>.makeStream()
        let authority = DispatchAuthority()
        let session = Session(events: [], fails: false)
        let inference = HostedAuthoringInference(
            budget: .init(inputBytes: 4096, outputBytes: 4096, inputTokens: 150, outputTokens: 100)
        ) { _ in
            setup.continuation.yield(())
            var resume = finishSetup.stream.makeAsyncIterator()
            _ = await resume.next()
            return session
        }
        let proposal = Task {
            defer { setup.continuation.finish() }
            return try await inference.propose(
                passages: [passage],
                document: document,
                componentID: component,
                accounting: .init(
                    reserve: { _, _ in await authority.reserve() },
                    releaseUnattempted: {
                        #expect(!Task.isCancelled)
                        await authority.release()
                    },
                    reconcile: { _ in Issue.record("A request was never attempted") }
                ),
                authorize: { try await authority.check() }
            )
        }

        var prepared = setup.stream.makeAsyncIterator()
        _ = await prepared.next()
        if cancel {
            proposal.cancel()
        } else {
            await authority.revoke()
        }
        finishSetup.continuation.finish()
        if cancel {
            await #expect(throws: CancellationError.self) { try await proposal.value }
        } else {
            await #expect(throws: BudgetError.denied) { try await proposal.value }
        }
        #expect(await authority.reserved == 1)
        #expect(await authority.released == 1)
        #expect(await session.context.isEmpty)
        #expect(await session.dispatches == 0)
    }
}

extension HostedAuthoringInferenceTests {
    @Test(arguments: [true, false])
    func correctionAcceptsOnlyCitedWordingForTheServerFinding(valid: Bool) async throws {
        let passages = [passage, HostedAuthoringInference.Passage(location: "p2", text: "Gut geschlafen?")]
        var original = try JSONDecoder().decode(AuthoringProposalShape.self, from: Data(modelJSON.utf8)).proposal(componentID: component.uuidString)
        original.instrument.administrationLanguages = ["en", "de"]
        let decimal = "12345678901234567890.12345678901234567890"
        let questionnaire = original.instrument.data.questionnaire.replacingOccurrences(
            of: #""linkId":"sleep""#, with: #""linkId":"sleep","initial":[{"valueDecimal":\#(decimal)}]"#
        )
        original.instrument.data = .init(questionnaire: questionnaire)
        let correction = try #require(try HostedAuthoringCorrection.next(for: original, passages: passages))
        let reply = valid ? #"{"quote":"Gut geschlafen?","location":"p2"}"# : #"{"quote":"Wrong wording","location":"p2"}"#
        let session = Session(events: generation(text: reply, usage: usage), fails: false)
        let inference = HostedAuthoringInference(
            budget: .init(inputBytes: 4096, outputBytes: 4096, inputTokens: 150, outputTokens: 100),
            correction: correction
        ) { _ in session }
        let accounting = HostedAuthoringInference.Accounting(
            reserve: { _, _ in }, releaseUnattempted: {}, reconcile: { #expect($0.isFinal) }
        )
        func generate() async throws -> HostedAuthoringInference.Proposal {
            try await inference.propose(passages: passages, document: document, componentID: component, accounting: accounting, authorize: {})
        }
        if valid {
            let proposal = try await generate()
            #expect(proposal.instrument.data.questionnaire.contains(decimal))
            #expect(proposal.componentId == original.componentId)
            #expect(proposal.scenarios == original.scenarios)
            #expect(proposal.citations.first == original.citations.first)
            #expect(proposal.citations.last?.language == "de")
            #expect(try HostedAuthoringCorrection.next(for: proposal, passages: passages) == nil)
        } else {
            await #expect(throws: HostedAuthoringInference.Rejection.invalidProposal) { try await generate() }
        }
        let context = await session.context
        let payload = try #require(JSONSerialization.jsonObject(with: Data(context[1].content.utf8)) as? [String: Any])
        let finding = try #require(payload["finding"] as? [String: String])
        #expect(finding["language"] == "de")
        #expect(finding["path"] == "Questionnaire.item[0].text")
        #expect(await session.dispatches == 1)
    }

    @Test
    func questionnaireMetadataUsesAValidatedPassageAndPreservesItemCitations() throws {
        var draft = try JSONDecoder().decode(AuthoringProposalShape.self, from: Data(modelJSON.utf8)).proposal(componentID: component.uuidString)
        draft.instrument.administrationLanguages = ["en", "de"]
        let questionnaire = draft.instrument.data.questionnaire.replacingOccurrences(of: #""item":"#, with: #""title":"Rest","item":"#)
        draft.instrument.data = .init(questionnaire: questionnaire)
        let passages = [passage, HostedAuthoringInference.Passage(location: "p2", text: "Ruhe")]
        let missing = try #require(try HostedAuthoringCorrection.next(for: draft, passages: passages))
        #expect(missing.finding.path == "Questionnaire.title")
        let corrected = try missing.applying(.init(location: "p2", quote: "Ruhe"), passages: passages)
        #expect(corrected.citations == draft.citations + [
            .init(path: "Questionnaire.title", language: "de", location: "p2", quote: "Ruhe")
        ])
        let remaining = try #require(try HostedAuthoringCorrection.next(for: corrected, passages: passages))
        #expect(remaining.finding.path == "Questionnaire.item[0].text")
    }
}
