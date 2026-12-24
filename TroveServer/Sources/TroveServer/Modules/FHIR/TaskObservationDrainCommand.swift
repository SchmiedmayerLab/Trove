// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import PostgresNIO
import Vapor


/// Drains one bounded page of pending receipts without starting the HTTP server or background services.
struct TaskObservationDrainCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "limit", help: "Maximum pending receipts to inspect, 1–25 (default 5).") var limit: Int?
        @Option(name: "seconds", help: "Processing budget, 1–900 seconds (default 300).") var seconds: Int?
        @Option(name: "after", help: "Resume strictly after the supplied completion UUID.") var after: String?
    }

    enum Outcome: String, CaseIterable {
        case committed, alreadyHandled, refused, deferred, validationUnavailable, preparationFailed, busy, writeUncertain, writeFailed
    }

    struct Report {
        var counts: [Outcome: Int] = [:]
        var cursor: UUID?
        var budgetExhausted = false
        var pageMayContinue = false

        var needsAttention: Bool {
            budgetExhausted || counts.contains { outcome, count in
                outcome != .committed && outcome != .alreadyHandled && count > 0
            }
        }
    }

    private struct Services {
        let store: TaskObservationDerivationStore
        let preparation: TaskObservationPreparation
        let writer: TaskObservationWorkerWriter
    }

    static let name = "drain-task-observations"
    let auditConfiguration: AuditConfiguration

    var help: String {
        "Validate and finalize one page of admitted task observation receipts."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let limit = signature.limit ?? 5
        let seconds = signature.seconds ?? 300
        let after = signature.after.flatMap(UUID.init(uuidString:))
        guard (1...25).contains(limit), (1...900).contains(seconds), signature.after == nil || after != nil else {
            throw ServerError.badRequest("Use a valid drain limit, time budget and completion cursor")
        }
        try Task.checkCancellation()
        let app = context.application
        let database = app.db(.psql)
        let writer = TaskObservationWorkerWriter(database: try await DatabaseConfiguration.configureTaskObservationWriter(for: app))
        let keyring = try SourceIdentityKeyring.load(file: Environment.get("SOURCE_IDENTITY_KEYRING_FILE") ?? "")
        let (validator, applicationDevice) = try Self.validation(for: app)
        let storage = ObjectStorageService(provider: try S3ObjectStorageProvider(application: app, config: .init()))
        let report: Report
        do {
            let services = Services(
                store: .init(database: database, keys: .init(keyring: keyring)),
                preparation: .init(
                    artifacts: .init(database: database, storage: storage),
                    validator: validator,
                    application: applicationDevice,
                    host: .current()
                ),
                writer: writer
            )
            report = try await drain(
                services: services,
                limit: limit,
                after: after,
                deadline: ContinuousClock.now.advanced(by: .seconds(seconds))
            )
        } catch {
            try? await storage.shutdown()
            throw error
        }
        try await storage.shutdown()
        let summary = Outcome.allCases.map { "\($0.rawValue)=\(report.counts[$0, default: 0])" }.joined(separator: " ")
        context.console.print("Task observation drain \(summary) budgetExhausted=\(report.budgetExhausted)")
        if report.pageMayContinue, let cursor = report.cursor {
            context.console.print("Resume this pass with --after \(cursor.uuidString.lowercased()).")
        }
        if report.needsAttention {
            throw ServerError.internalServerError("Task observation drain has deferred or refused receipts")
        }
        try Task.checkCancellation()
    }

    private func drain(
        services: Services,
        limit: Int,
        after: UUID?,
        deadline: ContinuousClock.Instant
    ) async throws -> Report {
        let candidates: [UUID]
        do {
            candidates = try await services.store.pending(after: after, limit: limit)
        } catch let error as CancellationError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw ServerError.internalServerError("Task observation pending receipts could not be read")
        }
        return try await Self.drainPage(candidates, limit: limit, after: after) { completionID in
            let audit = AuditEvent.Context(
                actor: .init(issuer: "urn:trove:system", subject: Self.name),
                applicationRevision: auditConfiguration.applicationRevision
            )
            return try await process(completionID, audit: audit, services: services, deadline: deadline)
        }
    }

    private func process(
        _ completionID: UUID,
        audit: AuditEvent.Context,
        services: Services,
        deadline: ContinuousClock.Instant
    ) async throws -> Outcome? {
        guard ContinuousClock.now < deadline else {
            return nil
        }
        let plan: TaskObservationDerivationStore.WorkerWrite
        do {
            guard let work = try await services.store.prepare(completionID: completionID, audit: audit) else {
                return .alreadyHandled
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                return nil
            }
            let prepared = try await services.preparation.prepare(work)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                return nil
            }
            plan = try await services.store.prepareWrite(prepared, audit: audit)
        } catch let error as CancellationError {
            throw error
        } catch {
            try Task.checkCancellation()
            return Self.outcome(of: error)
        }
        return try await Self.write(until: deadline) {
            try await Self.writeOnce {
                try await services.writer.writeOrReplay(plan)
            }
        }
    }
}


extension TaskObservationDrainCommand {
    static func outcome(of preparationError: any Error) -> Outcome {
        guard let error = preparationError as? ServerError else {
            return .preparationFailed
        }
        // Only this receipt waits for the server clock; the validator can still serve the remaining page.
        if ServerError.isClockDeferral(error) {
            return .deferred
        }
        switch error.status {
        case .serviceUnavailable: return .validationUnavailable
        case .forbidden, .conflict, .unprocessableContent, .contentTooLarge: return .refused
        default: return .preparationFailed
        }
    }

    static func drainPage(
        _ candidates: [UUID], limit: Int, after: UUID?, process: (UUID) async throws -> Outcome?
    ) async throws -> Report {
        var report = Report(cursor: after, pageMayContinue: candidates.count == limit)
        for completionID in candidates {
            if Task.isCancelled {
                report.pageMayContinue = true
                break
            }
            guard let outcome = try await process(completionID) else {
                report.budgetExhausted = true
                report.pageMayContinue = true
                break
            }
            report.counts[outcome, default: 0] += 1
            report.cursor = completionID
            if outcome == .validationUnavailable {
                // Leave the receipt queued. The operator can restart at the beginning or resume after this item.
                report.pageMayContinue = true
                break
            }
        }
        return report
    }

    private static func validation(for app: Application) throws -> (FHIRValidationClient, ApplicationDevice) {
        guard let endpoint = Environment.get("FHIR_VALIDATOR_URL"), !endpoint.isEmpty,
              let bundleID = Environment.get("TASK_OBSERVATION_APPLICATION_BUNDLE_ID"),
              let version = Environment.get("TASK_OBSERVATION_APPLICATION_VERSION"),
              bundleID.utf8.count <= 255, version.utf8.count <= 128 else {
            throw ServerError.internalServerError("Configure the pinned validator and task observation producer identity")
        }
        let validator = try FHIRValidationClient(application: app, endpoint: endpoint)
        _ = try validator.requireIdentity()
        return (validator, try ApplicationDevice(name: "Trove Server", bundleIdentifier: bundleID, version: version))
    }

    /// The closure owns one sealed plan. At most two transactions can attempt it.
    static func write(
        until deadline: ContinuousClock.Instant,
        attempt: @Sendable () async throws -> Outcome
    ) async throws -> Outcome? {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            return nil
        }
        let first = try await attempt()
        guard first == .busy || first == .writeUncertain, ContinuousClock.now < deadline else {
            return first
        }
        do {
            try await Task.sleep(for: .milliseconds(250))
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                return first
            }
            let retry = try await attempt()
            // Only an exact committed/replayed acknowledgement resolves an unknown outcome.
            return first == .writeUncertain && retry != .committed ? .writeUncertain : retry
        } catch is CancellationError where first == .writeUncertain {
            return .writeUncertain
        }
    }

    private static func writeOnce(
        _ attempt: @Sendable () async throws -> TaskObservationWorkerWriter.Outcome
    ) async throws -> Outcome {
        try Task.checkCancellation()
        do {
            switch try await attempt() {
            case .committed: return .committed
            case .retryBusy: return .busy
            }
        } catch let error as CancellationError {
            throw error
        } catch TaskObservationWorkerWriter.CommitFailure.uncertain {
            return .writeUncertain
        } catch let error as PSQLError {
            try Task.checkCancellation()
            return writeOutcome(for: error)
        } catch {
            try Task.checkCancellation()
            return .writeFailed
        }
    }

    static func writeOutcome(for error: PSQLError) -> Outcome {
        switch error.serverInfo?[.sqlState] {
        case "23514": return .refused
        case "55000": return .deferred
        case "55P03", "40P01", "40001", "57014": return .busy
        default: return .writeFailed
        }
    }
}
