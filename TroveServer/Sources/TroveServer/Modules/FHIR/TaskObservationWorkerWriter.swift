// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import NIOCore
import PostgresNIO
import SQLKit
import Synchronization
import TroveAPITypes


/// The inactive worker draft can execute only the complete receipt write, after trusted preparation commits.
struct TaskObservationWorkerWriter: Sendable {
    enum Outcome: Sendable, Equatable {
        case committed(eventID: UUID, receivedAt: Date)
        case retryBusy
    }

    enum CommitFailure: Error, Equatable {
        case rolledBack
        case uncertain
    }

    let database: any Database

    /// For an ambiguous commit, call again with this same plan on a fresh transaction. The database can either
    /// replay the committed event or complete the original write if the earlier attempt rolled back.
    func writeOrReplay(_ plan: TaskObservationDerivationStore.WorkerWrite) async throws -> Outcome {
        let prepared = plan.projection.prepared
        let event = plan.projection.event
        let projection = try Self.json(Projection(event: event, outputURLs: plan.projection.outputURLs, keyContext: prepared.keyContext))
        let context = try Self.json(AuditInput(plan.audit))
        do {
            return try await Self.transaction(on: database) { sql in
                let rows = try await sql.raw("""
                    SELECT event_id, received_at FROM public.trove_write_task_observation_draft(
                        \(bind: prepared.receipt.completionID), \(bind: prepared.keyContext.sourceID), \(bind: prepared.receipt.version),
                        \(bind: prepared.receiptJSON), \(bind: plan.eventID), \(bind: event.eventIdentifierSystem), \(bind: event.eventIdentifierValue),
                        \(bind: event.rawBytes), \(bind: event.validatorIdentity), \(bind: plan.intent.serialized),
                        CAST(\(bind: projection) AS jsonb), CAST(\(bind: context) AS jsonb)
                    )
                    """)
                    .all()
                return try Self.acknowledgement(rows, expectedEventID: plan.eventID)
            }
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "55P03" {
            // The transaction has unwound. A caller may start a new attempt with the original plan.
            return .retryBusy
        }
    }
}


extension TaskObservationWorkerWriter {
    static func transaction<Value: Sendable>(
        on database: any Database, _ write: @escaping @Sendable (any SQLDatabase) async throws -> Value
    ) async throws -> Value {
        guard !database.inTransaction, let postgres = database as? any PostgresDatabase else {
            throw AuditError.unsupportedDatabase
        }
        let cancelled = Mutex(false)
        @Sendable
        func checkCancellation() throws {
            if cancelled.withLock({ $0 }) {
                throw CancellationError()
            }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let operation = postgres.withConnection { connection in
                connection.eventLoop.makeFutureWithTask {
                    try checkCancellation()
                    let sql = connection.sql(queryLogLevel: nil)
                    do {
                        try await sql.raw("BEGIN ISOLATION LEVEL READ COMMITTED").run()
                        try await sql.raw("SET CONSTRAINTS ALL DEFERRED").run()
                        try checkCancellation()
                        let result = try await write(sql)
                        // The future overload submits COMMIT on this connection before returning.
                        // Cancellation can win before submission, but cannot interrupt receipt of its reply.
                        let commit: EventLoopFuture<PostgresQueryResult> = try cancelled.withLock { isCancelled in
                            guard !isCancelled else { throw CancellationError() }
                            return connection.query("COMMIT", logger: postgres.logger)
                        }
                        try await confirmCommit {
                            try await commit.get().metadata.command
                        }
                        return result
                    } catch {
                        do {
                            try await sql.raw("ROLLBACK").run()
                        } catch {
                            try? await connection.close()
                        }
                        throw error
                    }
                }
            }
            return try await operation.get()
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func confirmCommit(_ command: () async throws -> String) async throws {
        let tag: String
        do {
            tag = try await command()
        } catch let error as PSQLError where error.code == .server && isCommitRollback(error.serverInfo?[.sqlState]) {
            throw error
        } catch {
            // Once COMMIT is dispatched, a missing or undecodable acknowledgement can hide a committed write.
            throw CommitFailure.uncertain
        }
        switch tag {
        case "COMMIT": break
        case "ROLLBACK": throw CommitFailure.rolledBack
        default: throw CommitFailure.uncertain
        }
    }

    private static func isCommitRollback(_ sqlState: String?) -> Bool {
        guard let sqlState else {
            return false
        }
        return sqlState.hasPrefix("23") || ["40001", "40P01", "55P03"].contains(sqlState)
    }
}


extension TaskObservationWorkerWriter {
    struct AuditInput: Encodable {
        let actorIssuer: String
        let actorSubject: String
        let correlationId: UUID

        init(_ context: AuditEvent.Context) throws {
            guard (1...2048).contains(context.actor.issuer.utf8.count), (1...255).contains(context.actor.subject.utf8.count),
                  context.initiator == nil, context.executingClientID == nil, context.delegationID == nil else {
                throw AuditError.invalidMetadata
            }
            actorIssuer = context.actor.issuer
            actorSubject = context.actor.subject
            correlationId = context.correlationID
        }
    }

    struct Projection: Encodable {
        let keyContext: KeyContext
        let recordSystem: String
        let recordValue: String
        let writerSystem: String?
        let writerValue: String?
        let writerVersion: String?
        let recordedSeconds: Int64
        let recordedFraction: String
        let contextSystem: String
        let contextValue: String
        let points: [Point]

        init(event: ValidatedExchangeEvent, outputURLs: Set<String>, keyContext: SourceIdentityKeyContext) throws {
            let revision = try ClinicalRecordRevision(event)
            guard revision.kind == "active", event.recordings.isEmpty, event.outputDependencies.isEmpty,
                  event.questionnaireContexts.count == 1, let context = event.questionnaireContexts.first,
                  (1...512).contains(event.outputs.count), event.outputs.count == outputURLs.count,
                  Set(event.outputs.map(\.fullURL)) == outputURLs, event.derivations.count == outputURLs.count,
                  Set(event.derivations.map(\.outputFullURL)) == outputURLs,
                  event.derivations.allSatisfy({ $0.target == .local(context.fullURL) }) else { throw FHIRValidationClient.invalid }
            self.keyContext = KeyContext(keyContext)
            recordSystem = revision.identifier.system
            recordValue = revision.identifier.value
            writerSystem = revision.writer?.system
            writerValue = revision.writer?.value
            writerVersion = revision.version
            recordedSeconds = revision.recorded.seconds
            recordedFraction = revision.recorded.fraction
            contextSystem = context.identifier.system
            contextValue = context.identifier.value
            points = try event.outputs.map(Point.init)
        }
    }
}


extension TaskObservationWorkerWriter {
    struct KeyContext: Encodable {
        let keyId: UUID
        let epoch: String
        let identifierRoot: String
        let repositorySystem: String
        let repositoryValue: String

        init(_ context: SourceIdentityKeyContext) {
            keyId = context.keyID
            epoch = context.epoch.rawValue
            identifierRoot = context.identifierRoot
            repositorySystem = context.repository.system.rawValue
            repositoryValue = context.repository.value
        }
    }

    struct Point: Encodable {
        enum CodingKeys: String, CodingKey {
            case url, profile, code
            case identifierSystem = "identifier_system"
            case identifierValue = "identifier_value"
            case codeSystem = "code_system"
            case effectiveAt = "effective_at"
            case effectiveSeconds = "effective_seconds"
            case effectiveFraction = "effective_fraction"
            case valueKind = "value_kind"
            case quantityValue = "quantity_value"
            case quantitySystem = "quantity_system"
            case quantityCode = "quantity_code"
            case valueCodeSystem = "value_code_system"
            case valueCode = "value_code"
        }

        let url: String
        let profile: String
        let identifierSystem: String
        let identifierValue: String
        let codeSystem: String
        let code: String
        let effectiveAt: String
        let effectiveSeconds: Int64
        let effectiveFraction: String
        let valueKind: String
        let quantityValue: String?
        let quantitySystem: String?
        let quantityCode: String?
        let valueCodeSystem: String?
        let valueCode: String?

        init(_ output: ValidatedExchangeEvent.Output) throws {
            let value = output.value
            guard ["quantity", "coded", "components"].contains(value.kind), output.measurementBounds.end == nil,
                  output.sourceRepositoryKind == nil, output.sourceTypeIdentifier == nil, output.rowExtent == nil else {
                throw FHIRValidationClient.invalid
            }
            url = output.fullURL
            profile = output.profile
            identifierSystem = output.sourceOutputIdentifier.system
            identifierValue = output.sourceOutputIdentifier.value
            codeSystem = output.codeSystem
            code = output.code
            effectiveAt = try TroveDateTranscoder().encode(output.effectiveAt)
            effectiveSeconds = output.measurementBounds.start.seconds
            effectiveFraction = output.measurementBounds.start.fraction
            valueKind = value.kind
            quantityValue = value.quantityValue
            quantitySystem = value.quantitySystem
            quantityCode = value.quantityCode
            valueCodeSystem = value.codingSystem
            valueCode = value.codingCode
        }
    }
}


extension TaskObservationWorkerWriter {
    static func acknowledgement(_ rows: [any SQLRow], expectedEventID: UUID) throws -> Outcome {
        guard rows.count == 1, let row = rows.first,
              try row.decode(column: "event_id", as: UUID.self) == expectedEventID else { throw ServerError.unexpectedError }
        let receivedAt = try row.decode(column: "received_at", as: Date.self)
        guard receivedAt.timeIntervalSinceReferenceDate.isFinite else { throw ServerError.unexpectedError }
        return .committed(eventID: expectedEventID, receivedAt: receivedAt)
    }

    private static func json(_ value: some Encodable) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard data.count <= FHIRValidationClient.maximumBytes else { throw FHIRValidationClient.invalid }
        return String(decoding: data, as: UTF8.self)
    }
}
