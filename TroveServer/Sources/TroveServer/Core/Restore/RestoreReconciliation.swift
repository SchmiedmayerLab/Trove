//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import SQLKit


/// Settles the work that a restored database still holds as open, then records the generation that may be served.
///
/// The replaced database may have dispatched that work after the recovery point, so nothing is dispatched again.
enum RestoreReconciliation {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case runtimeConnected(sessions: Int)

        var description: String {
            switch self {
            case .runtimeConnected(let sessions):
                "The server or the artifact cleanup is connected to the database (sessions: \(sessions)). Stop both before restore reconcile."
            }
        }
    }

    struct Outcome: Equatable, Sendable {
        var erasedJobs = 0
        var settledReservations = 0
    }

    /// Runs as the owner of the schema in one transaction. A database that already holds `generation` stays unchanged, so a
    /// repeated run never erases the work of a reconciled database in service. Any other database stays unchanged while a
    /// runtime login is connected to it.
    ///
    /// Only the platform event names `restoreOperator`. The events of the erased jobs belong to studies, whose teams read them.
    static func run(
        _ generation: DatabaseGeneration,
        on database: any Database,
        auditContext: AuditEvent.Context,
        operatedBy restoreOperator: RestoreOperator? = nil
    ) async throws -> Outcome {
        guard database is any PostgresDatabase else { throw DatabaseInitialization.Failure.postgresRequired }
        // A server on a reconciled database never waits for a repeated run. The read stays outside the transaction, where its
        // lock would let two runs deadlock.
        if try await DatabaseGeneration.stored(on: database) == generation.id {
            return Outcome()
        }
        let outcome = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw DatabaseInitialization.Failure.postgresRequired }
            try await TeamRows.useReadCommitted(on: transaction)
            try await sql.raw("SET LOCAL lock_timeout = '15s'").run()
            // A server that starts from here on waits for its read of the generation and then finds the new one. A concurrent
            // run waits as well and then finds the generation recorded.
            try await sql.raw("LOCK TABLE database_generation IN ACCESS EXCLUSIVE MODE").run()
            var outcome = Outcome()
            guard try await DatabaseGeneration.stored(on: transaction) != generation.id else {
                return outcome
            }
            let sessions = try await runtimeSessions(on: sql)
            guard sessions == 0 else { throw Failure.runtimeConnected(sessions: sessions) }
            var erased: Int
            repeat {
                erased = try await StudyService.eraseUnappliedAuthoringJobs(auditContext: auditContext, on: transaction)
                outcome.erasedJobs += erased
            } while erased > 0
            outcome.settledReservations = try await HostedAuthoringUsage.settleOpenReservations(on: transaction)
            try await AuditRepository.recordMutation(event(generation, outcome, restoreOperator, context: auditContext), on: transaction)
            try await sql.raw("DELETE FROM database_generation").run()
            try await sql.raw("INSERT INTO database_generation (id) VALUES (\(bind: generation.id))").run()
            return outcome
        }
        try await generation.requireStored(on: database)
        return outcome
    }

    static func event(
        _ generation: DatabaseGeneration, _ outcome: Outcome, _ restoreOperator: RestoreOperator?, context: AuditEvent.Context
    ) -> AuditEvent {
        var context = context
        context.initiator = restoreOperator?.actor
        let counts = "erased-jobs/\(outcome.erasedJobs)/settled-reservations/\(outcome.settledReservations)"
        let version = restoreOperator.map { "\(counts)/records/\($0.records)" } ?? counts
        return .init(context: context, action: .restoreReconciled, scope: .platform, target: .init(id: generation.id, version: version))
    }

    /// Counts the sessions of the runtime logins on this database. These logins are the ones the operator granted access to
    /// the generation; its owner's own sessions do not count. PostgreSQL shows the login and the database of every session
    /// to every role and hides only what the session does.
    static func runtimeSessions(on sql: any SQLDatabase) async throws -> Int {
        let row = try await sql.raw("""
            SELECT count(*) AS count FROM pg_catalog.pg_stat_activity
            WHERE datname = pg_catalog.current_database() AND usesysid IN (
                SELECT entry.grantee FROM pg_catalog.pg_class relation, pg_catalog.aclexplode(relation.relacl) entry
                WHERE relation.oid = 'public.database_generation'::pg_catalog.regclass AND entry.grantee <> relation.relowner)
            """)
            .first()
        guard let row else { throw ServerError.unexpectedError }
        return try row.decode(column: "count", as: Int.self)
    }
}
