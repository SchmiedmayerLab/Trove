//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Logging
import Testing
@testable import TroveServer


@Suite(.timeLimit(.minutes(1)))
struct DatabaseReadinessTests {
    private actor Reads {
        private struct Refused: Error {}

        private(set) var count = 0
        private(set) var finished = 0
        private var isReleased = false
        private var pending: [CheckedContinuation<Void, Never>] = []

        func finish(failing: Bool) throws {
            count += 1
            if failing {
                throw Refused()
            }
        }

        func hold() async {
            count += 1
            if !isReleased {
                await withCheckedContinuation { pending.append($0) }
            }
            finished += 1
        }

        /// Holds the first read and refuses every later one.
        func holdFirst() async throws {
            if count >= 1 {
                try finish(failing: true)
            } else {
                await hold()
            }
        }

        func release() {
            isReleased = true
            pending.forEach { $0.resume() }
            pending = []
        }
    }

    @Test(arguments: [false, true])
    func concurrentAndLaterRequestsShareOneRead(failing: Bool) async {
        let reads = Reads()
        let readiness = DatabaseReadiness(logger: Logger(label: "test"), lifetime: .seconds(600), limit: .seconds(600)) {
            try await reads.finish(failing: failing)
        }
        let answers = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { await readiness.isReady() }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(answers == Array(repeating: !failing, count: 8))
        #expect(await readiness.isReady() == !failing)
        #expect(await reads.count == 1)
    }

    @Test
    func anExpiredAnswerIsReadAgain() async {
        let reads = Reads()
        let readiness = DatabaseReadiness(logger: Logger(label: "test"), lifetime: .zero, limit: .seconds(600)) {
            try await reads.finish(failing: false)
        }
        #expect(await readiness.isReady())
        #expect(await readiness.isReady())
        #expect(await reads.count == 2)
    }

    @Test
    func aLateAnswerOfTheLatestReadCounts() async throws {
        let reads = Reads()
        let readiness = DatabaseReadiness(logger: Logger(label: "test"), lifetime: .seconds(600), limit: .milliseconds(10)) {
            await reads.hold()
        }
        #expect(await !readiness.isReady())
        #expect(await !readiness.isReady())
        await reads.release()
        while await !readiness.isReady() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await reads.count == 1)
    }

    @Test
    func atMostTwoReadsAreUnfinished() async throws {
        let reads = Reads()
        let readiness = DatabaseReadiness(logger: Logger(label: "test"), lifetime: .zero, limit: .milliseconds(10)) {
            await reads.hold()
        }
        for _ in 0..<4 {
            #expect(await !readiness.isReady())
        }
        while await reads.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await !readiness.isReady())
        #expect(await reads.count == 2)
        await reads.release()
        while await !readiness.isReady() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func aLateAnswerNeverReplacesTheOneOfALaterRead() async throws {
        let reads = Reads()
        let readiness = DatabaseReadiness(logger: Logger(label: "test"), lifetime: .milliseconds(200), limit: .milliseconds(10)) {
            try await reads.holdFirst()
        }
        while await reads.count < 2 {
            #expect(await !readiness.isReady())
            try await Task.sleep(for: .milliseconds(5))
        }
        await reads.release()
        while await reads.finished == 0 {
            try await Task.sleep(for: .milliseconds(1))
        }
        for _ in 0..<5 {
            #expect(await !readiness.isReady())
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
