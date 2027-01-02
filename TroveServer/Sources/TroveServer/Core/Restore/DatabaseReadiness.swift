//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import Logging
import SQLKit
import Vapor


/// Answers whether the database holds the configured generation.
///
/// The route needs no authentication, so concurrent requests share a read and later ones reuse its answer for a few
/// seconds. A failed read and one that exceeds the time limit answer that the server is not ready. A read may never
/// return, for example after the database host disappeared, so a later request starts another one beside it.
actor DatabaseReadiness {
    private enum State {
        case unknown
        case reading
        case answered(Bool, until: ContinuousClock.Instant)
    }

    private static let maximumUnfinishedReads = 2

    private let logger: Logger
    private let lifetime: Duration
    private let limit: Duration
    private let read: @Sendable () async throws -> Void
    private var state = State.unknown
    private var latestRead = 0
    private var unfinishedReads = 0
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    init(logger: Logger, lifetime: Duration = .seconds(5), limit: Duration = .seconds(2), read: @escaping @Sendable () async throws -> Void) {
        self.logger = logger
        self.lifetime = lifetime
        self.limit = limit
        self.read = read
    }

    /// `GET <path>/ready` answers 503 while the database does not hold the configured generation or does not answer.
    /// It is separate from the liveness route, so an unavailable database does not restart the server.
    static func register(on app: Application, path: [PathComponent], generation: DatabaseGeneration?, lifetime: Duration = .seconds(5)) {
        let readiness = generation.map { generation in
            DatabaseReadiness(logger: app.logger, lifetime: lifetime) { try await read(generation, on: app.db) }
        }
        app.get(path + ["ready"]) { _ async throws -> [String: String] in
            guard await readiness?.isReady() ?? true else { throw Abort(.serviceUnavailable) }
            return ["status": "ok"]
        }
    }

    /// PostgreSQL ends the statement at the time limit, so a read that waits for a lock returns its connection.
    private static func read(_ generation: DatabaseGeneration, on database: any Database) async throws {
        try await database.transaction { transaction in
            if transaction is any PostgresDatabase, let sql = transaction as? any SQLDatabase {
                try await sql.raw("SET LOCAL statement_timeout = '2s'").run()
            }
            try await generation.requireStored(on: transaction)
        }
    }

    func isReady() async -> Bool {
        switch state {
        case let .answered(isReady, until) where until > .now:
            return isReady
        case .reading:
            break
        case .unknown, .answered:
            guard unfinishedReads < Self.maximumUnfinishedReads else {
                return false
            }
            startReading()
        }
        return await withCheckedContinuation { waiting.append($0) }
    }

    private func startReading() {
        state = .reading
        latestRead += 1
        unfinishedReads += 1
        let number = latestRead
        let timer = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else {
                return
            }
            logger.error("Not ready: the database did not answer in time.")
            answer(false)
        }
        Task {
            var isReady = false
            do {
                try await read()
                isReady = true
            } catch {
                logger.error("Not ready: \((error as? DatabaseGeneration.Failure)?.description ?? "the database generation could not be read.")")
            }
            timer.cancel()
            unfinishedReads -= 1
            // A late result never replaces the answer of a later read.
            if number == latestRead {
                answer(isReady)
            }
        }
    }

    private func answer(_ isReady: Bool) {
        state = .answered(isReady, until: .now + lifetime)
        for continuation in waiting {
            continuation.resume(returning: isReady)
        }
        waiting = []
    }
}
