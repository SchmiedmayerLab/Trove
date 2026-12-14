// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveLLM
import HTTPTypes
import OpenAPIRuntime
import Synchronization
import Testing
@testable import TroveServer


struct InferenceConnectionCheckTests {
    private final class Session: LLMGenerationSession {
        @MainActor var state: LLMState = .ready
        @MainActor var context: LLMContext = []
        let events: [LLMGenerationEvent]
        let beforeEvents: @Sendable () async throws -> Void
        let failsAfterEvents: Bool

        init(
            events: [LLMGenerationEvent],
            failsAfterEvents: Bool = false,
            beforeEvents: @escaping @Sendable () async throws -> Void = {}
        ) {
            self.events = events
            self.failsAfterEvents = failsAfterEvents
            self.beforeEvents = beforeEvents
        }

        func generateEvents() async throws -> AsyncThrowingStream<LLMGenerationEvent, any Error> {
            try await beforeEvents()
            return AsyncThrowingStream { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish(throwing: failsAfterEvents ? TransportFailure() : nil)
            }
        }

        func generate() async throws -> AsyncThrowingStream<String, any Error> {
            Issue.record("Connection check must inspect request and generation results")
            return AsyncThrowingStream { $0.finish() }
        }

        func cancel() {}
    }

    private final class DeadlineSession: LLMGenerationSession {
        @MainActor var state: LLMState = .ready
        @MainActor var context: LLMContext = []
        private let events = AsyncThrowingStream<LLMGenerationEvent, any Error>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let cancelCount = Mutex(0)
        private let usage = LLMTokenUsage(inputTokens: 23, outputTokens: 2)
        private let finishesOnCancel: Bool

        init(finishesOnCancel: Bool) {
            self.finishesOnCancel = finishesOnCancel
        }

        func generateEvents() async throws -> AsyncThrowingStream<LLMGenerationEvent, any Error> {
            var request = LLMRequestResult(request: 1, attempt: 1, status: .completed)
            request.usage = usage
            events.continuation.yield(.requestFinished(request))
            started.continuation.yield(())
            return events.stream
        }

        func generate() async throws -> AsyncThrowingStream<String, any Error> {
            Issue.record("Connection check must inspect request and generation results")
            return AsyncThrowingStream { $0.finish() }
        }

        func cancel() {
            cancelCount.withLock { $0 += 1 }
            guard finishesOnCancel else {
                return
            }
            events.continuation.yield(.finished(.init(status: .cancelled, attempts: 1, usage: usage)))
            events.continuation.finish(throwing: CancellationError())
        }
    }

    private struct TransportFailure: Error {}

    private struct Scenario: Sendable {
        let evidence: InferenceConnectionCheck.Evidence
        var text = "OK"
        var status: LLMGenerationStatus = .completed
        var terminalStatus: LLMGenerationStatus?
        var reason: LLMFinishReason?
        var attempt = 1
        var totalAttempts = 1
        var outputTokens: Int? = 2
        var inputTokens: Int? = 23
        var duplicateRequest = false
        var extraEvent = false
        var missingFinish = false
        var terminalOutput: Int?
        var duplicateInput: Int?
        var failsAfterEvents = false
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func deadlineDrainsCancelGeneratedSummary(finishesOnCancel: Bool) async {
        let session = DeadlineSession(finishesOnCancel: finishesOnCancel)
        let check = InferenceConnectionCheck(timeout: .milliseconds(50)) { _ in .init(session, terminalUsage: { $0.usage }) }
        let expected: InferenceConnectionCheck.Evidence = finishesOnCancel ? .finished(.failed, input: 23, output: 2) : .unknown
        #expect(await check.run() == expected)
        #expect(session.cancelCount.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func callerCancellationDrainsCancelGeneratedSummary() async throws {
        let session = DeadlineSession(finishesOnCancel: true)
        let check = InferenceConnectionCheck { _ in .init(session, terminalUsage: { $0.usage }) }
        let task = Task { await check.run() }
        defer { task.cancel() }
        var started = session.started.stream.makeAsyncIterator()
        try #require(await started.next() != nil)
        task.cancel()
        #expect(await task.value == .finished(.failed, input: 23, output: 2))
        #expect(session.cancelCount.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func checkReturnsBeforeAReaderThatIgnoresCancellation(cancelCaller: Bool) async throws {
        let parked = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let released = AsyncStream<Bool>.makeStream()
        let result = AsyncStream<InferenceConnectionCheck.Evidence>.makeStream()
        let session = Session(events: []) {
            await withCheckedContinuation { parked.continuation.yield($0) }
            released.continuation.yield(Task.isCancelled)
        }
        let timeout: Duration = cancelCaller ? .seconds(10) : .milliseconds(50)
        let check = InferenceConnectionCheck(timeout: timeout) { _ in .init(session) }
        let task = Task {
            result.continuation.yield(await check.run())
            result.continuation.finish()
        }
        defer { task.cancel() }
        var reader = parked.stream.makeAsyncIterator()
        let release = try #require(await reader.next())
        if cancelCaller {
            task.cancel()
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(2))
            result.continuation.finish()
        }
        defer { watchdog.cancel() }
        var outcome = result.stream.makeAsyncIterator()
        let evidence = await outcome.next()
        release.resume()
        var completion = released.stream.makeAsyncIterator()
        #expect(await completion.next() == true)
        #expect(evidence == .unknown)
        await task.value
    }

    @Test(arguments: [2, 15])
    func partialTerminalUsageDoesNotInheritProvisionalOutput(_ output: Int) async {
        let merged = LLMTokenUsage(inputTokens: 23, outputTokens: output)
        var request = LLMRequestResult(request: 1, attempt: 1, status: .completed)
        request.usage = merged
        let session = Session(events: [
            .textDelta("OK"), .requestFinished(request), .finished(.init(status: .completed, attempts: 1, usage: merged))
        ])
        let expected: InferenceConnectionCheck.Evidence = output > 8 ? .uncertainOverrun(input: 23, output: output) : .unknown
        let pinned = InferenceConnectionCheck { _ in .init(session) }
        let partial = InferenceConnectionCheck { _ in .init(session, terminalUsage: { _ in .init(inputTokens: 23) }) }
        #expect(await pinned.run() == expected)
        #expect(await partial.run() == expected)
    }

    @Test(arguments: [#"{"store":true}"#, #"{"store":false,"store_responses":true}"#])
    func refusalDuringGenerationRetainsConservativeEvidence(_ json: String) async throws {
        let endpoint = try #require(URL(string: "https://provider.example/v1"))
        let destination = HostedAuthoringRoute.GroveEndpoint(url: endpoint, model: "fixture-model")
        let session = Session(events: []) {
            let gate = destination.checkDispatchGate(maximumWireBytes: 256, authorize: { try await $0() })
            let request = HTTPRequest(method: .post, scheme: "https", authority: "provider.example", path: "/responses")
            _ = try await gate.intercept(
                request, body: HTTPBody(Data(json.utf8)), baseURL: endpoint, operationID: "createResponse"
            ) { _, _, _ in
                Issue.record("Refused connection check reached transport")
                return (.init(status: .ok), nil)
            }
        }
        let check = InferenceConnectionCheck { _ in .init(session) }
        #expect(await check.run() == .unknown)
    }

    @Test(arguments: [
        Scenario(evidence: .finished(.passed, input: 23, output: 2)),
        Scenario(evidence: .finished(.failed, input: 23, output: 2), terminalStatus: .cancelled),
        Scenario(evidence: .unknown, status: .cancelled),
        Scenario(evidence: .unknown, terminalStatus: .failed),
        Scenario(evidence: .finished(.failed, input: 23, output: 2), text: "wrong"),
        Scenario(evidence: .finished(.failed, input: 23, output: 2), text: String(repeating: "x", count: 33)),
        Scenario(evidence: .unknown, attempt: 2),
        Scenario(evidence: .unknown, totalAttempts: 2),
        Scenario(evidence: .uncertainOverrun(input: 170, output: 2), attempt: 2, inputTokens: 170, missingFinish: true),
        Scenario(evidence: .uncertainOverrun(input: 23, output: 15), totalAttempts: 2, terminalOutput: 15),
        Scenario(evidence: .finished(.failed, input: 23, output: 9), outputTokens: 9),
        Scenario(evidence: .finished(.failed, input: 160, output: 2), inputTokens: 160),
        Scenario(evidence: .unknown, status: .failed, failsAfterEvents: true),
        Scenario(evidence: .unknown, status: .failed),
        Scenario(evidence: .uncertainOverrun(input: 160, output: 0), status: .failed, outputTokens: 0, inputTokens: 160, failsAfterEvents: true),
        Scenario(
            evidence: .finished(.failed, input: 23, output: 8),
            status: .incomplete,
            terminalStatus: .cancelled,
            reason: .outputLimit,
            outputTokens: 8
        ),
        Scenario(evidence: .uncertainOverrun(input: 160, output: nil), outputTokens: nil, inputTokens: 160),
        Scenario(evidence: .unknown, inputTokens: nil),
        Scenario(evidence: .unknown, duplicateRequest: true),
        Scenario(evidence: .uncertainOverrun(input: 160, output: 2), duplicateRequest: true, duplicateInput: 160),
        Scenario(evidence: .unknown, extraEvent: true),
        Scenario(evidence: .uncertainOverrun(input: 160, output: 2), inputTokens: 160, missingFinish: true),
        Scenario(evidence: .uncertainOverrun(input: 23, output: 17), terminalOutput: 17),
        Scenario(evidence: .unknown, missingFinish: true)
    ])
    private func acceptsOnlyOneBoundedCompleteFixedInputCheck(_ scenario: Scenario) async {
        let use = LLMTokenUsage(inputTokens: scenario.inputTokens, outputTokens: scenario.outputTokens)
        var request = LLMRequestResult(request: 1, attempt: scenario.attempt, status: scenario.status)
        request.reason = scenario.reason
        request.usage = use
        var events: [LLMGenerationEvent] = [.textDelta(scenario.text), .requestFinished(request)]
        if scenario.duplicateRequest {
            var duplicate = request
            duplicate.usage = .init(inputTokens: scenario.duplicateInput ?? use.inputTokens, outputTokens: use.outputTokens)
            events.append(.requestFinished(duplicate))
        }
        if !scenario.missingFinish {
            let summary = LLMTokenUsage(inputTokens: use.inputTokens, outputTokens: scenario.terminalOutput ?? use.outputTokens)
            events.append(.finished(.init(status: scenario.terminalStatus ?? scenario.status, attempts: scenario.totalAttempts, usage: summary)))
        }
        if scenario.extraEvent {
            events.append(.textDelta("late"))
        }
        let session = Session(events: events, failsAfterEvents: scenario.failsAfterEvents)
        let check = InferenceConnectionCheck { limit in
            #expect(limit == 8)
            return .init(session, terminalUsage: { $0.usage })
        }
        #expect(await check.run() == scenario.evidence)
        await MainActor.run {
            #expect(session.context.count == 1)
            #expect(session.context.first?.role == .user)
            #expect(session.context.first?.content == "Reply with exactly OK.")
        }
    }
}
