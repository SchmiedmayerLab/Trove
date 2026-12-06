//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Synchronization


/// Invalidation and terminal journal writes for one captured session take the same lock.
public final class JournalSessionFence: Sendable {
    private let active = Mutex(true)

    public init() {}

    public func invalidate() {
        active.withLock { $0 = false }
    }

    func commit(
        to journal: isolated EventDeliveryJournal,
        or error: any Error = EventDeliveryDrainer.DeliveryError.authenticationRequired,
        _ write: @Sendable (isolated EventDeliveryJournal) throws -> Void
    ) throws {
        try whileActive(or: error) { try write(journal) }
    }

    func whileActive<Result>(or error: any Error, _ operation: () throws -> Result) throws -> Result {
        try active.withLock { active in
            guard active else { throw error }
            return try operation()
        }
    }
}
