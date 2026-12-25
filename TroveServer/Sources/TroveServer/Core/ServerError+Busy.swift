// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncKit
import PostgresNIO


extension ServerError {
    /// Whether another transaction held a needed lock for longer than `lock_timeout`, or at all when the statement does not wait.
    static func isLockTimeout(_ error: any Error) -> Bool {
        (error as? PSQLError)?.serverInfo?[.sqlState] == "55P03"
    }

    /// The answer to work that waited too long for a lock or a connection. Nothing was written, so the same request can be repeated.
    static func busy(for error: any Error) -> Self? {
        guard isLockTimeout(error) || error is ConnectionPoolTimeoutError else {
            return nil
        }
        return Self(status: .serviceUnavailable, title: "Service Busy", detail: "Retry the unchanged request")
    }

    /// Whether the request is answered with 503, also when the identity provider is unavailable.
    static func isTemporary(_ error: any Error) -> Bool {
        busy(for: error) != nil || (error as? Self)?.status == .serviceUnavailable
    }
}
