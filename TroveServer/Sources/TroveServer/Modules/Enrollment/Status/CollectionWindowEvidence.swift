//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer


/// What the study knows about one expected data window. Missing data alone never becomes a failure:
/// a failure needs a recorded source fact, and a window without any known source stays unknown.
struct CollectionWindowEvidence {
    typealias State = Components.Schemas.StudyParticipantCollectionStatus.StatePayload
    typealias Failure = Components.Schemas.StudyParticipantCollectionStatus.FailurePayload

    enum Source: Equatable {
        /// No source for the window is bound to the participant.
        case unknown
        /// `revokedAt` is set only when every participant app source is revoked; `lastDelivery` is the latest
        /// participant app output the study received for this enrollment.
        case participantApp(revokedAt: Date?, lastDelivery: Date?)
        /// Everything the provider stored or changed for the window by `acceptedThrough` is accepted. `history` covers what
        /// it stored before collection of the window began.
        case provider(acceptedThrough: Date?, history: ProviderHistoryState?, failure: Failure?)
        /// A provider connection exists, and nothing more is collected, because the study closed its data collection.
        case collectionEnded
    }

    let start: Date
    let end: Date?
    let lastDelivery: Date?
    /// An output of the window that could also belong to another provider registration's window.
    let unattributed: Bool
    let refused: Int
    let source: Source

    func outcome(now: Date) -> (state: State, failure: Failure?) {
        let scanEnd = min(end ?? now, now)
        guard start < scanEnd else {
            return (.notExpected, nil)
        }
        let ended = end.map { $0 <= now } ?? false
        switch source {
        case .unknown:
            return deliveredOrRefused() ?? (.unknown, nil)
        case let .participantApp(revokedAt, appDelivery):
            return participantApp(revokedAt: revokedAt, appDelivery: appDelivery, ended: ended)
        case let .provider(acceptedThrough, history, failure):
            let checked = history == .complete && acceptedThrough.map { $0 >= scanEnd } ?? false
            if !checked, let failure {
                return (.knownFailure, failure)
            }
            if let result = deliveredOrRefused() {
                return result
            }
            if unattributed {
                return (.unknown, nil)
            }
            return !checked && ended ? (.delayed, nil) : (.noDataYet, nil)
        case .collectionEnded:
            return deliveredOrRefused() ?? (unattributed ? .unknown : .noDataYet, nil)
        }
    }

    private func participantApp(revokedAt: Date?, appDelivery: Date?, ended: Bool) -> (state: State, failure: Failure?) {
        if let revokedAt, revokedAt < end ?? .distantFuture {
            return (.knownFailure, .sourceRevoked)
        }
        if let result = deliveredOrRefused() {
            return result
        }
        // After the window ends, only a later study delivery from the app shows that it synchronized past the window.
        guard ended, let end, appDelivery.map({ $0 < end }) ?? true else {
            return (.noDataYet, nil)
        }
        return revokedAt == nil ? (.delayed, nil) : (.knownFailure, .sourceRevoked)
    }

    private func deliveredOrRefused() -> (state: State, failure: Failure?)? {
        if lastDelivery != nil {
            return (.delivered, nil)
        }
        return refused > 0 ? (.knownFailure, .recordsRefused) : nil
    }
}
