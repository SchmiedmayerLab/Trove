// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct TaskObservationDrainCommandTests {
    private actor Attempts {
        private(set) var eventIDs: [UUID] = []

        func record(_ eventID: UUID) -> Int {
            eventIDs.append(eventID)
            return eventIDs.count
        }
    }

    @Test
    func retriesBusyAtMostOnceWithTheSameSealedIdentity() async throws {
        let attempts = Attempts()
        let eventID = UUID()
        let outcome = try await TaskObservationDrainCommand.write(until: .now + .seconds(10)) {
            _ = await attempts.record(eventID)
            return .busy
        }
        #expect(outcome == .busy)
        #expect(await attempts.eventIDs == [eventID, eventID])
    }

    @Test
    func commitAcknowledgementStopsTheRetry() async throws {
        let attempts = Attempts()
        let eventID = UUID()
        let outcome = try await TaskObservationDrainCommand.write(until: .now + .seconds(10)) {
            let count = await attempts.record(eventID)
            return count == 1 ? .busy : .committed
        }
        #expect(outcome == .committed)
        #expect(await attempts.eventIDs == [eventID, eventID])
    }

    @Test
    func exhaustedBudgetStartsNoWrite() async throws {
        let attempts = Attempts()
        let eventID = UUID()
        let outcome = try await TaskObservationDrainCommand.write(until: .now - .seconds(1)) {
            _ = await attempts.record(eventID)
            return .busy
        }
        #expect(outcome == nil)
        #expect(await attempts.eventIDs.isEmpty)
    }

    @Test
    func cancellationBetweenAttemptsStartsNoSecondWrite() async {
        let attempts = Attempts()
        let eventID = UUID()
        let task = Task {
            try await TaskObservationDrainCommand.write(until: .now + .seconds(10)) {
                _ = await attempts.record(eventID)
                withUnsafeCurrentTask { $0?.cancel() }
                return .busy
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await attempts.eventIDs == [eventID])
    }

    @Test
    func cancellationAfterAnUnknownCommitPreservesTheUnknownOutcome() async throws {
        let attempts = Attempts()
        let eventID = UUID()
        let task = Task {
            try await TaskObservationDrainCommand.write(until: .now + .seconds(10)) {
                _ = await attempts.record(eventID)
                withUnsafeCurrentTask { $0?.cancel() }
                return .writeUncertain
            }
        }
        #expect(try await task.value == .writeUncertain)
        #expect(await attempts.eventIDs == [eventID])
    }

    @Test(arguments: [TaskObservationDrainCommand.Outcome.refused, .committed])
    func ambiguousCommitRequiresAnExactAcknowledgement(retry: TaskObservationDrainCommand.Outcome) async throws {
        let attempts = Attempts()
        let eventID = UUID()
        let outcome = try await TaskObservationDrainCommand.write(until: .now + .seconds(10)) {
            let count = await attempts.record(eventID)
            return count == 1 ? .writeUncertain : retry
        }
        #expect(outcome == (retry == .committed ? .committed : .writeUncertain))
        #expect(await attempts.eventIDs == [eventID, eventID])
    }

    @Test
    func validatorFailureOffersAContinuationWithoutSettlingTheReceipt() async throws {
        let unavailable = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let valid = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
        var pending = [unavailable, valid]
        let first = try await TaskObservationDrainCommand.drainPage(pending, limit: 2, after: nil) { id in
            #expect(id == unavailable)
            return .validationUnavailable
        }
        #expect(first.cursor == unavailable && first.pageMayContinue && first.needsAttention)
        #expect(first.counts == [.validationUnavailable: 1])

        let cursor = try #require(first.cursor)
        let next = try await TaskObservationDrainCommand.drainPage(pending.filter { $0 > cursor }, limit: 2, after: cursor) { id in
            #expect(id == valid)
            pending.removeAll { $0 == id }
            return .committed
        }
        #expect(next.counts == [.committed: 1])
        #expect(pending == [unavailable])
    }

    @Test
    func consentAheadOfTheClockDefersOnlyItsReceipt() async throws {
        let deferred = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let valid = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
        let now = Date()
        let clockDeferral = ServerError.deferred(until: now.addingTimeInterval(60), asOf: now, title: "Synthetic", detail: "Synthetic")
        let report = try await TaskObservationDrainCommand.drainPage([deferred, valid], limit: 5, after: nil) { id in
            id == deferred ? TaskObservationDrainCommand.outcome(of: clockDeferral) : .committed
        }
        #expect(report.counts == [.deferred: 1, .committed: 1])
        #expect(report.cursor == valid && report.needsAttention)
        #expect(TaskObservationDrainCommand.outcome(of: FHIRValidationClient.unavailable) == .validationUnavailable)
        #expect(TaskObservationDrainCommand.outcome(of: ConsentCollectionTimeline.inconsistent) == .refused)
    }
}
