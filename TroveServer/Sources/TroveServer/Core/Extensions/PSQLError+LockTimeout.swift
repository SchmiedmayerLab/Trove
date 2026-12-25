// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import PostgresNIO


extension PSQLError {
    /// Whether another transaction held a needed row for longer than `lock_timeout`. Nothing was written, so repeating is safe.
    static func isLockTimeout(_ error: any Error) -> Bool {
        (error as? PSQLError)?.serverInfo?[.sqlState] == "55P03"
    }
}
