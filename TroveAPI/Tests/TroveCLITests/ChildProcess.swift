//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if os(macOS) || os(Linux)

import Foundation


/// A launched fixture process that a test can stop from any thread.
///
/// On macOS, `Process.waitUntilExit()` without a termination handler also waits for the termination notification
/// when the calling thread has launched a `Process` object at the same address, including a deallocated one.
/// Foundation delivers that notification on the run loop of the launching thread. A test that suspends between
/// launching and waiting can resume on such a thread while the launching thread never runs its run loop, and the
/// wait never returns. The termination handler reports the exit without a run loop.
final class ChildProcess {
    private let process: Process
    private let exited = DispatchSemaphore(value: 0)

    /// Launches the process, replacing any termination handler.
    init(launching process: Process) throws {
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        self.process = process
    }

    /// Terminates the process if it is still running and waits until it has exited.
    func stop() {
        if process.isRunning {
            process.terminate()
        }
        exited.wait()
        exited.signal()
    }
}

#endif
