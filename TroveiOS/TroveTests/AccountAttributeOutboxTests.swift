//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient


struct AccountAttributeOutboxTests {
    /// A refused reading leaves the device; one ahead of the server clock is sent again.
    @Test
    func onlyADeferredReadingIsKept() throws {
        let outbox = AccountAttributeOutbox(scope: UUID().uuidString)
        let refused = try outbox.delivery(for: .badRequest(.init(body: .applicationProblemJson(.init(title: "Bad Request", status: 400)))))
        #expect(refused == .rejected)
        let deferred = try outbox.delivery(for: .serviceUnavailable(.init(
            headers: .init(retryAfter: "30"),
            body: .applicationProblemJson(.init(title: "Observation Time Not Reached", status: 503))
        )))
        #expect(deferred == .retry)
    }
}
