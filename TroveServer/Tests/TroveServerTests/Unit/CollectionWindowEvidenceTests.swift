// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct CollectionWindowEvidenceTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let hour: TimeInterval = 3600

    private static func window(
        from start: TimeInterval = -2 * hour,
        until end: TimeInterval? = nil,
        delivered: TimeInterval? = nil,
        unattributed: Bool = false,
        refused: Int = 0,
        source: CollectionWindowEvidence.Source = .unknown
    ) -> (state: CollectionWindowEvidence.State, failure: CollectionWindowEvidence.Failure?) {
        CollectionWindowEvidence(
            start: now.addingTimeInterval(start),
            end: end.map { now.addingTimeInterval($0) },
            lastDelivery: delivered.map { now.addingTimeInterval($0) },
            unattributed: unattributed,
            refused: refused,
            source: source
        )
        .outcome(now: now)
    }

    private static func app(revoked: TimeInterval? = nil, synced: TimeInterval? = nil) -> CollectionWindowEvidence.Source {
        .participantApp(revokedAt: revoked.map { now.addingTimeInterval($0) }, lastDelivery: synced.map { now.addingTimeInterval($0) })
    }

    private static func provider(
        covered: TimeInterval? = nil, failure: CollectionWindowEvidence.Failure? = nil, history: ProviderHistoryState = .complete
    ) -> CollectionWindowEvidence.Source {
        .provider(acceptedThrough: covered.map { now.addingTimeInterval($0) }, history: history, failure: failure)
    }

    @Test
    func windowOutsideTheScheduleIsNotExpectedWhateverItsSourceReports() {
        for source in [Self.app(revoked: -Self.hour), Self.provider(failure: .providerError), .unknown] {
            #expect(Self.window(from: Self.hour, source: source) == (.notExpected, nil))
            // A later revision can close a future range before it starts, which leaves an empty window.
            #expect(Self.window(from: -Self.hour, until: -Self.hour, source: source) == (.notExpected, nil))
        }
    }

    @Test
    func startedWindowWithoutDataIsNoDataYetUntilItsSourceShowsADelay() {
        #expect(Self.window(source: Self.app()) == (.noDataYet, nil))
        #expect(Self.window(source: Self.provider(covered: -Self.hour)) == (.noDataYet, nil))
        // An ended window is still not missing once the app synchronized past it or the provider checked it.
        #expect(Self.window(until: -Self.hour, source: Self.app(synced: -Self.hour / 2)) == (.noDataYet, nil))
        #expect(Self.window(until: -Self.hour, source: Self.provider(covered: -Self.hour)) == (.noDataYet, nil))
    }

    @Test
    func endedWindowWithoutSynchronizationOrScanIsDelayed() {
        #expect(Self.window(until: -Self.hour, source: Self.app()) == (.delayed, nil))
        #expect(Self.window(until: -Self.hour, source: Self.app(synced: -1.5 * Self.hour)) == (.delayed, nil))
        #expect(Self.window(until: -Self.hour, source: Self.provider(covered: -1.5 * Self.hour)) == (.delayed, nil))
        // Data from before collection began can still be missing although current data is complete.
        #expect(Self.window(until: -Self.hour, source: Self.provider(covered: -Self.hour, history: .loading)) == (.delayed, nil))
        // Nothing is overdue once the study closed its data collection.
        #expect(Self.window(until: -Self.hour, source: .collectionEnded) == (.noDataYet, nil))
        #expect(Self.window(until: -Self.hour, delivered: -1.5 * Self.hour, source: .collectionEnded) == (.delivered, nil))
        #expect(Self.window(until: -Self.hour, refused: 1, source: .collectionEnded) == (.knownFailure, .recordsRefused))
        #expect(Self.window(until: -Self.hour, unattributed: true, source: .collectionEnded) == (.unknown, nil))
    }

    @Test
    func recordedSourceFailuresAreKnownFailures() {
        #expect(Self.window(source: Self.app(revoked: -Self.hour)) == (.knownFailure, .sourceRevoked))
        #expect(Self.window(until: -Self.hour, source: Self.app(revoked: -Self.hour / 2)) == (.knownFailure, .sourceRevoked))
        for failure in [CollectionWindowEvidence.Failure.providerDisconnected, .reauthorizationRequired, .providerError] {
            #expect(Self.window(source: Self.provider(failure: failure)) == (.knownFailure, failure))
            #expect(Self.window(delivered: -Self.hour, source: Self.provider(covered: -Self.hour, failure: failure)) == (.knownFailure, failure))
        }
        #expect(Self.window(refused: 2, source: Self.app()) == (.knownFailure, .recordsRefused))
        #expect(Self.window(refused: 1, source: .unknown) == (.knownFailure, .recordsRefused))
    }

    @Test
    func failuresAfterTheWindowWasCompleteDoNotChangeIt() {
        // The app synchronized after the window and was revoked later; the window itself is complete.
        #expect(Self.window(until: -Self.hour, source: Self.app(revoked: -Self.hour / 4, synced: -Self.hour / 2)) == (.noDataYet, nil))
        #expect(Self.window(until: -Self.hour, delivered: -1.5 * Self.hour, source: Self.app(revoked: -Self.hour / 4)) == (.delivered, nil))
        #expect(Self.window(until: -Self.hour, source: Self.provider(covered: -Self.hour, failure: .providerDisconnected)) == (.noDataYet, nil))
    }

    @Test
    func deliveredWindowStaysDeliveredWithRefusals() {
        #expect(Self.window(delivered: -Self.hour, refused: 3, source: Self.app()) == (.delivered, nil))
        #expect(Self.window(until: -Self.hour, delivered: -1.5 * Self.hour, source: Self.provider()) == (.delivered, nil))
    }

    @Test
    func unknownSourcesAndUnattributedOutputsNeverBecomeMissingData() {
        #expect(Self.window(source: .unknown) == (.unknown, nil))
        #expect(Self.window(until: -Self.hour, source: .unknown) == (.unknown, nil))
        #expect(Self.window(until: -Self.hour, unattributed: true, source: Self.provider()) == (.unknown, nil))
        #expect(Self.window(until: -Self.hour, delivered: -1.5 * Self.hour, unattributed: true, source: Self.provider()) == (.delivered, nil))
    }
}
