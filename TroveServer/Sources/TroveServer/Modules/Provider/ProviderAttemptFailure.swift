//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import PostgresNIO


/// Why the last attempt of a checkpoint failed. Every kind retries with the same backoff; none hides another checkpoint.
enum ProviderAttemptFailure: Sendable, Equatable {
    case transient(notBefore: Date?)
    case capacity
    case source
    case authority

    enum Kind: String, Sendable { case transient, capacity, source, authority }

    var kind: Kind {
        switch self {
        case .transient: .transient
        case .capacity: .capacity
        case .source: .source
        case .authority: .authority
        }
    }

    /// Transient errors are listed one by one. An unknown error is a failure that people can see.
    static func classify(_ error: any Error) -> Self {
        if let retry = error as? ProviderTransportRetry {
            return .transient(notBefore: retry.notBefore)
        }
        if let error = error as? ServerError, [.badGateway, .serviceUnavailable, .gatewayTimeout].contains(error.status) {
            return .transient(notBefore: nil)
        }
        if PSQLError.isLockTimeout(error) {
            return .transient(notBefore: nil)
        }
        return switch error as? ProviderFailure {
        case .transient: .transient(notBefore: nil)
        case .capacityExceeded: .capacity
        case .scopeLost, .fenced, .reauthorizationRequired, .ambiguousAccount: .authority
        default: .source
        }
    }

    /// 60 seconds, doubling to one hour. A provider's own retry time can extend it to one day.
    func nextAttempt(failures: Int, now: Date) -> Date {
        let backoff = now.addingTimeInterval(min(60 * pow(2, Double(failures - 1)), 3600))
        guard case .transient(let notBefore?) = self else {
            return backoff
        }
        return min(max(backoff, notBefore), now.addingTimeInterval(86_400))
    }
}
