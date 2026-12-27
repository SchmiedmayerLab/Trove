// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT


/// How long one publisher process may wait for Secrets Manager in total. After a write, its reads can disagree for minutes.
struct CertificateSettlingBudget: Sendable {
    /// The Job's activeDeadlineSeconds in publisher.yaml covers this limit and the work around it.
    static let limit = Duration.seconds(600)
    static let interval = Duration.seconds(5)

    private let deadline: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
        deadline = now() + Self.limit
    }

    func pause() async throws {
        guard now() + Self.interval <= deadline else { throw CertificatePublisher.Failure.unsettledHistory }
        try await sleep(Self.interval)
    }
}
