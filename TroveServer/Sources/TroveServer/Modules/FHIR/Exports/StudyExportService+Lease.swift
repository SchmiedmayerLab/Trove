// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT


extension StudyService {
    /// Renews the lease on its own connection until the attempt is published, loses the lease or is cancelled.
    func maintainExportLease(_ lease: StudyExportExecution.Lease, wait: @Sendable () async throws -> Void) async throws {
        while true {
            try await wait()
            try Task.checkCancellation()
            do {
                if try await exportLeaseHeartbeat.renew(lease) {
                    continue
                }
                // A committed file ends the lease too.
                guard try await exportLeaseHeartbeat.isPublished(lease) else {
                    throw ServerError.conflict("Export execution lease expired or was replaced")
                }
                return
            } catch where ServerError.busy(for: error) != nil {
                // Publication holds the execution from its last renewal to its commit, or another export uses the connection.
                // The lease lasts for five waits, and one that expires meanwhile ends the attempt here or at publication.
                continue
            }
        }
    }
}
