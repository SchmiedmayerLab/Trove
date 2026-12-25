// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


/// Server time for task admission and for stored times that a response returns. Tests bind a fixed instant to check windows,
/// cutoffs and DST days.
enum TaskClock {
    /// Read through ``now()``, which also cuts a bound time.
    @TaskLocal static var source: @Sendable () -> Date = { Date() }

    /// A whole microsecond, which both databases and the API keep. The clock on Linux is finer.
    static func now() -> Date {
        source().flooredToMicrosecond
    }

    /// Runs a database transaction with the caller's clock. The driver runs the closure in a new task,
    /// which does not inherit task-local values.
    static func transaction<Result: Sendable>(
        on database: any Database,
        _ body: @escaping @Sendable (any Database) async throws -> Result
    ) async throws -> Result {
        let clock = source
        return try await database.transaction { transaction in
            try await $source.withValue(clock) { try await body(transaction) }
        }
    }
}
