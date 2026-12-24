// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import TroveAPIServer


extension ConsentService {
    typealias TaskFailureReceipt = Components.Schemas.TaskFailureReceipt

    /// The stored receipt for the command, or nil when the session has no failure yet.
    static func storedFailure(
        task: String, session: UUID, command: UUID, store: TaskOccurrenceStore
    ) async throws -> TaskFailureReceipt? {
        guard let row = try await store.sql.raw(
            "SELECT id, task_id, command_id, version, receipt FROM task_failures WHERE session_id = \(bind: session)"
        )
            .first() else { return nil }
        let receipt = try JSONDecoder().decode(TaskFailureReceipt.self, from: Data(row.decode(column: "receipt", as: String.self).utf8))
        let id = try row.decode(column: "id", as: UUID.self)
        guard try row.decode(column: "task_id", as: String.self) == task,
              try row.decode(column: "version", as: Int64.self) == receipt.version,
              UUID(uuidString: receipt.id) == id, receipt.taskId == task, UUID(uuidString: receipt.sessionId) == session else {
            throw ServerError.internalServerError("Stored task failure does not match its session")
        }
        guard try row.decode(column: "command_id", as: UUID.self) == command else {
            throw ServerError.conflict("The task already has a different outcome")
        }
        return receipt
    }

    private static func recordFailure(
        task: String, session: UUID, command: UUID, admission: (failedAt: Date, version: Int64), store: TaskOccurrenceStore
    ) async throws -> TaskFailureReceipt {
        let id = UUID()
        let (failedAt, version) = admission
        let receipt = TaskFailureReceipt(
            id: id.uuidString.lowercased(),
            taskId: task,
            sessionId: session.uuidString.lowercased(),
            version: version,
            failedAt: failedAt
        )
        let json = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        try await store.sql.raw(
            """
            INSERT INTO task_failures (id, task_id, session_id, command_id, version, receipt)
            VALUES (\(bind: id), \(bind: task), \(bind: session), \(bind: command), \(bind: version), \(bind: json))
            """
        )
            .run()
        try await AuditRepository.recordMutation(
            .init(context: store.audit, action: .taskFailed, scope: store.scope, target: .init(id: id, version: "\(version)/\(task)")),
            on: store.database
        )
        try await TaskReceiptTransaction.disclose(id, store: store)
        return receipt
    }

    /// Records that the participant attempted the occurrence in its session but could not complete it.
    ///
    /// The failure is final and excludes completion and excusal. It is admitted under the same conditions as a completion.
    func failTask(task: String, session: UUID, command: UUID, failedAt: Date) async throws -> TaskFailureReceipt {
        let failedAt = try TaskOccurrenceStore.microseconds(failedAt)
        let owner = try await owner(of: task)
        return try await withTask(owner, access: .outcome) { store in
            let started = try await TaskReceiptTransaction.requireSession(task: task, id: session, store: store)
            if let receipt = try await Self.storedFailure(task: task, session: session, command: command, store: store) {
                guard receipt.failedAt == failedAt else {
                    throw ServerError.conflict("The task already has a different outcome")
                }
                try await TaskReceiptTransaction.disclose(receipt.id.requireId(), store: store)
                try TaskReceiptTransaction.requireUnexpiredEnrollment(store, at: TaskClock.now())
                return receipt
            }
            let evidence = started.evidence
            let now = TaskClock.now()
            let declaredTime = try TroveDateTranscoder().encode(failedAt)
            let ceilingRefusal = TaskResultEvidence.deviceTimeBeyondCeiling
            try TaskResultEvidence.requireWithinCeiling(declaredTime, at: now, refusal: ceilingRefusal)
            let pauses = try await evidence.checkPendingOutcome(task: task, store: store, now: now)
            // The device time of the attempt decides the window and is recorded as the failure time.
            try TaskAdmission.checkWindow(opens: evidence.window.start, cutoff: evidence.window.end, now: failedAt)
            // As for authored times, a whole-second failure time may share the second of the session start.
            guard failedAt >= evidence.startedAt.flooredToSecond else {
                throw ServerError.conflict("The failure precedes the session start")
            }
            try TaskResultEvidence.requireReached(declaredTime, at: now)
            try TaskResultEvidence.requireOutsidePauses(
                declaredTime, pauses: pauses, refusal: ServerError.conflict("The task failure occurred while the study was paused")
            )
            let (version, _) = try await TaskReceiptTransaction.admitOutcome(
                store: store, evidence: evidence, recorded: declaredTime, ceilingRefusal: ceilingRefusal
            )
            return try await Self.recordFailure(task: task, session: session, command: command, admission: (failedAt, version), store: store)
        }
    }
}


extension Controller {
    func failParticipantTask(_ input: Operations.FailParticipantTask.Input) async throws -> Operations.FailParticipantTask.Output {
        _ = try AuthContext.checkIsParticipant()
        let session = try Self.requireTaskSessionID(from: input.headers.ifMatch)
        guard case .json(let failure) = input.body else { throw ServerError.invalidRequestBody }
        let receipt = try await consentService.failTask(
            task: input.path.taskId,
            session: session,
            command: input.headers.idempotencyKey.requireId(),
            failedAt: failure.failedAt
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(receipt)))
    }
}
