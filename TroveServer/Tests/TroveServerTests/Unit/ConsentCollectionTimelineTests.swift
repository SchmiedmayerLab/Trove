//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import Testing
@testable import TroveServer


struct ConsentCollectionTimelineTests {
    @Test(arguments: [0.0, 5.0])
    func nextAdoptionClosesThePreviousWindowIncludingEqualTimestamps(offset: Double) throws {
        let first = Self.acceptance(revision: 1, time: 100)
        let second = Self.acceptance(revision: 3, time: 100 + offset)
        let windows = try ConsentCollectionTimeline.windows(
            [first, second], currentRevision: 3, stateVersion: 4, asOf: Date(timeIntervalSince1970: 200)
        )
        #expect(windows.count == 2)
        #expect(windows[0].acceptance.consentID == first.consentID)
        #expect(windows[0].end == second.acceptedAt)
        #expect(windows[1].end == nil)
    }

    @Test
    func noConsentHasNoCollectionWindow() throws {
        #expect(try ConsentCollectionTimeline.windows([], currentRevision: 3, stateVersion: 1, asOf: Date()).isEmpty)
    }

    @Test(arguments: ["backward-time", "nonfinite-time", "backward-revision", "backward-version", "duplicate-id"])
    func inconsistentHistoryFailsAsAWhole(failure: String) {
        let first = Self.acceptance(revision: 1, time: 100)
        let second = ConsentCollectionTimeline.Acceptance(
            consentID: failure == "duplicate-id" ? first.consentID : UUID(),
            publicationID: UUID(),
            revision: failure == "backward-revision" ? 1 : 2,
            stateVersion: failure == "backward-version" ? 2 : 3,
            acceptedAt: Date(timeIntervalSince1970: failure == "nonfinite-time" ? .nan : failure == "backward-time" ? 99 : 101)
        )
        #expect(throws: ServerError.self) {
            try ConsentCollectionTimeline.windows(
                [first, second],
                currentRevision: second.revision,
                stateVersion: 3,
                asOf: Date(timeIntervalSince1970: 200)
            )
        }
    }

    @Test(arguments: [
        (0.005, 503), (TaskResultEvidence.clockTolerance, 503), (TaskResultEvidence.clockTolerance + 1, 403)
    ])
    func acceptanceAheadOfTheClockIsRetryableOnlyWithinTheTolerance(ahead: Double, status: Int) throws {
        let history = [Self.acceptance(revision: 1, time: 100), Self.acceptance(revision: 2, time: 200)]
        let accepted = history[1].acceptedAt
        #expect {
            try ConsentCollectionTimeline.windows(history, currentRevision: 2, stateVersion: 3, asOf: accepted.addingTimeInterval(-ahead))
        } throws: { ($0 as? ServerError)?.status.code == status }
        #expect(try ConsentCollectionTimeline.windows(history, currentRevision: 2, stateVersion: 3, asOf: accepted).count == 2)
    }

    @Test
    func invalidEnrollmentEndIsNotRetryableWhileTheLastAcceptanceIsAhead() {
        let history = [Self.acceptance(revision: 1, time: 100), Self.acceptance(revision: 2, time: 110)]
        for end in [Date(timeIntervalSince1970: 110), Date(timeIntervalSince1970: 105), CollectionMeasurementWindow.latest.addingTimeInterval(1)] {
            #expect {
                try ConsentCollectionTimeline.windows(
                    history, currentRevision: 2, stateVersion: 3, asOf: Date(timeIntervalSince1970: 100), endsAt: end
                )
            } throws: { ($0 as? ServerError)?.status.code == 403 }
        }
        let windows = try? ConsentCollectionTimeline.windows(
            history, currentRevision: 2, stateVersion: 3, asOf: Date(timeIntervalSince1970: 110), endsAt: Date(timeIntervalSince1970: 120)
        )
        #expect(windows?.map(\.end) == [Date(timeIntervalSince1970: 110), Date(timeIntervalSince1970: 120)])
    }

    @Test
    func deferralTellsTheClientWhenToRetry() throws {
        let history = [Self.acceptance(revision: 1, time: 100.2)]
        let error = try #require(throws: ServerError.self) {
            try ConsentCollectionTimeline.windows(history, currentRevision: 1, stateVersion: 2, asOf: Date(timeIntervalSince1970: 40))
        }
        #expect(ServerError.isClockDeferral(error))
        #expect(error.clockWait == 61)
        #expect(error.httpResponse.0.headerFields[.retryAfter] == "61")
        #expect(!ServerError.isClockDeferral(FHIRValidationClient.unavailable))
    }

    @Test
    func inconsistentHistoryIsNotRetryableWhileItsLastAcceptanceIsAhead() {
        let history = [Self.acceptance(revision: 1, time: 101), Self.acceptance(revision: 2, time: 100.5)]
        #expect {
            try ConsentCollectionTimeline.windows(history, currentRevision: 2, stateVersion: 3, asOf: Date(timeIntervalSince1970: 100))
        } throws: { ($0 as? ServerError)?.status.code == 403 }
    }

    @Test(arguments: [(1, Int64(3)), (2, 2)])
    func enrollmentMustMatchItsLatestAcceptance(revision: Int, version: Int64) {
        #expect(throws: ServerError.self) {
            try ConsentCollectionTimeline.windows(
                [Self.acceptance(revision: 2, time: 100)], currentRevision: revision, stateVersion: version, asOf: Date()
            )
        }
    }

    @Test
    func historyLimitNeverSilentlyTruncatesEarlierAuthority() throws {
        var history = (1...1024).map { Self.acceptance(revision: $0, time: Double($0)) }
        #expect(try ConsentCollectionTimeline.windows(history, currentRevision: 1024, stateVersion: 1025, asOf: Date()).count == 1024)
        history.append(Self.acceptance(revision: 1025, time: 1025))
        #expect(throws: ServerError.self) {
            try ConsentCollectionTimeline.windows(history, currentRevision: 1025, stateVersion: 1026, asOf: Date())
        }
    }
}


extension ConsentCollectionTimelineTests {
    private static func acceptance(revision: Int, time: Double) -> ConsentCollectionTimeline.Acceptance {
        .init(
            consentID: UUID(),
            publicationID: UUID(),
            revision: revision,
            stateVersion: Int64(revision + 1),
            acceptedAt: Date(timeIntervalSince1970: time)
        )
    }
}
