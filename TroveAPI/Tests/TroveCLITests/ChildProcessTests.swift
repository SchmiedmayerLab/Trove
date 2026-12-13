//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if os(macOS) || os(Linux)

import Foundation
import Testing


struct ChildProcessTests {
    // Concurrent tasks suspend between launch and stop, so stops regularly resume on a cooperative thread that
    // launched an earlier `Process` object at the same address. `Process.waitUntilExit()` alone did not return in this pattern.
    @Test
    func stopReturnsAfterResumingOnAnotherThread() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<25 {
                        let process = Process()
                        #if os(Linux)
                        // Reset SIGTERM in the child before exec. Swift Testing workers can inherit it blocked.
                        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                        process.arguments = ["--default-signal=TERM", "/bin/sleep", "30"]
                        #else
                        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                        process.arguments = ["30"]
                        #endif
                        let child = try ChildProcess(launching: process)
                        try await Task.sleep(for: .milliseconds(1))
                        child.stop()
                        #expect(!process.isRunning)
                        #if os(Linux)
                        #expect(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM)
                        #endif
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}

#endif
