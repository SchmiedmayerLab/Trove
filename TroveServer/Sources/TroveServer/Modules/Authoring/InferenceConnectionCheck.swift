// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveLLM
import Synchronization


/// Tracks event ordering separately from charge evidence. A malformed stream can only increase its reservation.
struct InferenceUsageEvents {
    private(set) var request: LLMRequestResult?
    private(set) var terminal: LLMGenerationResult?
    private(set) var invalid = false
    private(set) var lowerBound = LLMTokenUsage()

    mutating func observe(_ event: LLMGenerationEvent) {
        let usage: LLMTokenUsage
        switch event {
        case .textDelta:
            if request != nil || terminal != nil { invalid = true }
            return
        case .requestFinished(let outcome):
            guard outcome.request > 0, outcome.attempt > 0 else {
                invalid = true
                return
            }
            if outcome.request != 1 || outcome.attempt != 1 || request != nil || terminal != nil { invalid = true }
            request = outcome
            usage = outcome.usage
        case .finished(let outcome):
            guard outcome.attempts > 0 else {
                invalid = true
                return
            }
            if outcome.attempts != 1 || request == nil || terminal != nil { invalid = true }
            terminal = outcome
            usage = outcome.usage
        }
        func maximum(_ first: Int?, _ second: Int?) -> Int? {
            [first, second].compactMap { $0 }.filter { $0 >= 0 }.max()
        }
        lowerBound = .init(
            inputTokens: maximum(lowerBound.inputTokens, usage.inputTokens),
            outputTokens: maximum(lowerBound.outputTokens, usage.outputTokens)
        )
    }
}


/// A connection check sends one fixed synthetic message. The registered route supplies a fresh, capped session.
struct InferenceConnectionCheck: Sendable {
    enum Outcome: String, Sendable {
        case passed
        case failed
    }

    enum Evidence: Sendable, Equatable {
        case notSent
        case finished(Outcome, input: Int, output: Int)
        case uncertainOverrun(input: Int?, output: Int?)
        case unknown

        var failingCheck: Self {
            guard case let .finished(_, input, output) = self else {
                return self
            }
            return .finished(.failed, input: input, output: output)
        }
    }

    private enum ReadSignal: Sendable {
        case evidence(Evidence)
        case stop
        case drainExpired
    }

    struct Session: Sendable {
        let generation: any LLMGenerationSession
        let gate: HostedAuthoringDispatchGate?
        // Only counts from the provider's terminal envelope can settle the reservation exactly.
        let terminalUsage: @Sendable (LLMRequestResult) -> LLMTokenUsage?

        init(
            _ generation: any LLMGenerationSession,
            gate: HostedAuthoringDispatchGate? = nil,
            terminalUsage: @escaping @Sendable (LLMRequestResult) -> LLMTokenUsage? = { _ in nil }
        ) {
            self.generation = generation
            self.gate = gate
            self.terminalUsage = terminalUsage
        }
    }

    static let outputTokenLimit = 8
    private static let prompt = "Reply with exactly OK."
    static let inputTokenLimit = 128
    static let timeoutSeconds = 10
    private static let responseByteLimit = 32
    private static let cancellationDrain: Duration = .milliseconds(250)

    let makeSession: @Sendable (_ outputTokenLimit: Int) throws -> Session
    private let timeout: Duration

    init(
        timeout: Duration = .seconds(Self.timeoutSeconds),
        makeSession: @escaping @Sendable (_ outputTokenLimit: Int) throws -> Session
    ) {
        self.timeout = timeout
        self.makeSession = makeSession
    }

    private static func read(_ dispatch: Session, observed: borrowing Mutex<InferenceUsageEvents>) async -> Evidence {
        var answer = ""
        var streamEnded = false
        var oversized = false
        do {
            try Task.checkCancellation()
            for try await event in try await dispatch.generation.generateEvents() {
                try Task.checkCancellation()
                let valid = observed.withLock {
                    $0.observe(event)
                    return !$0.invalid
                }
                if valid, case .textDelta(let text) = event {
                    if !oversized && text.utf8.count <= responseByteLimit - answer.utf8.count {
                        answer.append(text)
                    } else {
                        oversized = true
                    }
                }
            }
            streamEnded = true
        } catch {
            // Retain any evidence received before the stream failed.
        }
        return evidence(
            from: observed.withLock { $0 },
            dispatch: dispatch,
            validResponse: streamEnded && !Task.isCancelled && !oversized && answer.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
        )
    }

    private static func evidence(from observed: InferenceUsageEvents, dispatch: Session, validResponse: Bool) -> Evidence {
        let lowerBound = observed.lowerBound
        let overrun: Evidence = (lowerBound.inputTokens ?? 0) > inputTokenLimit || (lowerBound.outputTokens ?? 0) > outputTokenLimit
            ? .uncertainOverrun(input: lowerBound.inputTokens, output: lowerBound.outputTokens)
            : .unknown
        guard !observed.invalid, let request = observed.request, let finish = observed.terminal,
              finish.usage == request.usage,
              request.status == .completed || request.status == .incomplete,
              finish.status == request.status || finish.status == .cancelled,
              request.reason != .interrupted,
              let terminal = dispatch.terminalUsage(request),
              let input = terminal.inputTokens, input >= 0, let output = terminal.outputTokens, output >= 0 else { return overrun }
        guard validResponse, finish.status == .completed,
              input > 0, output > 0, input <= inputTokenLimit, output <= outputTokenLimit,
              request.reason == nil || request.reason == .stop else {
            return .finished(.failed, input: input, output: output)
        }
        return .finished(.passed, input: input, output: output)
    }

    private func drain(
        _ dispatch: Session, signals: AsyncStream<ReadSignal>, send: AsyncStream<ReadSignal>.Continuation
    ) async -> Evidence {
        let observed = Mutex(InferenceUsageEvents())
        // A provider can suspend a pull despite cancellation. The reader never owns finalization.
        let reader = Task {
            _ = send.yield(.evidence(await Self.read(dispatch, observed: observed)))
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            send.yield(.stop)
        }
        var grace: Task<Void, any Error>?
        defer {
            send.finish()
            deadline.cancel()
            grace?.cancel()
            if grace == nil {
                dispatch.gate?.cancelHandoff()
                dispatch.generation.cancel()
            }
            reader.cancel()
        }
        for await signal in signals {
            switch signal {
            case .evidence(let evidence):
                return grace == nil ? evidence : evidence.failingCheck
            case .stop:
                guard grace == nil else { continue }
                dispatch.gate?.cancelHandoff()
                deadline.cancel()
                grace = Task {
                    try await Task.sleep(for: Self.cancellationDrain)
                    send.yield(.drainExpired)
                }
                // Keep the reader live while provider cancellation publishes its final events.
                dispatch.generation.cancel()
            case .drainExpired:
                return Self.evidence(from: observed.withLock { $0 }, dispatch: dispatch, validResponse: false)
            }
        }
        return .unknown
    }

    /// Runs after the caller commits the check quota and its audit receipt.
    func run() async -> Evidence {
        guard !Task.isCancelled, let dispatch = try? makeSession(Self.outputTokenLimit) else {
            return .notSent
        }
        await MainActor.run {
            var context = LLMContext()
            context.append(userMessage: Self.prompt)
            dispatch.generation.context = context
        }
        let signals = AsyncStream<ReadSignal>.makeStream()
        let outcome = await withTaskCancellationHandler {
            guard !Task.isCancelled else {
                dispatch.generation.cancel()
                return Evidence.notSent
            }
            // Consume control signals in an uncancelled task so caller cancellation can start the drain.
            return await Task {
                await drain(dispatch, signals: signals.stream, send: signals.continuation)
            }.value
        } onCancel: {
            dispatch.gate?.cancelHandoff()
            signals.continuation.yield(.stop)
        }
        if await dispatch.gate?.close() == .notForwarded {
            return .notSent
        }
        return Task.isCancelled ? outcome.failingCheck : outcome
    }
}
