// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import NIOPosix
import Vapor


extension Application {
    /// A server process uses one event loop, because the database driver keeps a separate connection pool for every loop.
    /// One loop makes the limits in `DatabaseConfiguration` apply to the process on every host. Request handlers run on all CPUs.
    /// Network input and output, including TLS, run on this loop, so a process with more CPUs does not gain throughput there.
    static func server(_ environment: Environment) async throws -> Application {
        try await make(environment, .shared(MultiThreadedEventLoopGroup.singleton.next()))
    }
}
