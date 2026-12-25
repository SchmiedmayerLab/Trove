// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import CTroveDeliverySQLite
import Foundation
import TroveAPITypes


/// The locally retained delivery state of a participant task outcome.
public enum TaskOutcomeStatus: Equatable, Sendable {
    case pending(TaskOutcomeCommand)
    case accepted
    case rejected
    /// The study closed data collection or the task, and the server stated that it holds no receipt.
    case notSent
    /// Collection for the enrollment stopped, and the server has not stated whether it holds a receipt.
    case unconfirmed
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    /// Saves the outcome before synchronization. There is one immutable command per
    /// occurrence, including after acknowledgement or supersession. An exact retry reuses that command.
    @discardableResult
    public func stageTaskOutcome(
        _ payload: TaskOutcomeCommand.Payload,
        for session: OfflineTaskSession,
        idempotencyKey: UUID,
        expectedScope: DeliveryScope
    ) throws -> TaskOutcomeCommand {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        let enrollment = try Self.outcomeEnrollment(for: session)
        let task = session.assignment.id
        return try withOutcomeTransaction {
            try checkTaskEnrollment(enrollment)
            guard let retained = try readTaskSession(id: task, enrollment: enrollment) else { throw JournalError.unknownDelivery }
            guard retained == session else { throw JournalError.taskOutcomeConflict }
            let payload = try Self.normalize(payload)
            let command = TaskOutcomeCommand(idempotencyKey: idempotencyKey, session: retained, payload: payload)
            if let existing = try readOutcome(taskID: task) {
                guard existing.command == command else { throw JournalError.taskOutcomeConflict }
                return existing.command
            }
            if case .completion(let bytes) = payload, bytes.count > limits.maximumPayloadBytes {
                throw JournalError.capacityExceeded
            }
            let (evidence, response) = try Self.outcomeValues(for: command)
            try database.execute(
                "INSERT INTO task_outcome_outbox (task_id, command) VALUES (?, ?)",
                [.text(task), .blob(try JSONEncoder().encode(evidence))]
            )
            if let response {
                try database.execute("INSERT INTO task_outcome_response (task_id, content) VALUES (?, ?)", [.text(task), .blob(response)])
            }
            try checkByteLimit()
            return command
        }
    }

    /// Reads an occurrence's outcome independently of the pending queue. A recorded outcome stays readable after a stop.
    public func taskOutcomeStatus(id: String, enrollment: UUID, expectedScope: DeliveryScope) throws -> TaskOutcomeStatus? {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        guard Self.validTaskID(id) else { throw JournalError.invalidConfiguration }
        return try database.transaction {
            let isStopped = try collectionState().isStopped(enrollment)
            guard try readTaskSession(id: id, enrollment: enrollment) != nil else {
                guard !isStopped else { throw JournalError.sourceRevoked }
                return nil
            }
            if let discarded = try discardedOutcomeStatus(taskID: id) {
                return discarded
            }
            guard let stored = try readOutcome(taskID: id) else {
                guard !isStopped else { throw JournalError.sourceRevoked }
                return nil
            }
            if stored.superseded {
                return .rejected
            }
            guard stored.isPending else {
                return .accepted
            }
            return isStopped ? .unconfirmed : .pending(stored.command)
        }
    }

    /// Lists the assignments whose outcome the server has not accepted, also after a local stop.
    public func unsentTaskAssignments(
        enrollment: UUID, expectedScope: DeliveryScope
    ) throws -> [Components.Schemas.ParticipantTaskOccurrence] {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try database.query(
            """
            SELECT s.task_id, s.content FROM task_session s JOIN task_outcome_outbox o ON o.task_id = s.task_id
            WHERE s.enrollment_id = ? AND o.superseded = 0 AND o.acknowledgement = zeroblob(68) ORDER BY s.task_id
            """,
            [.text(enrollment.uuidString.lowercased())]
        ) { row in
            let id = try DeliverySQLite.text(row, 0)
            return try Self.decodeRetainedTaskSession(DeliverySQLite.blob(row, 1), id: id, enrollment: enrollment).assignment
        }
    }

    /// Reads outcome identities without loading any response bodies.
    public func recordedTaskOutcomeIDs(expectedScope: DeliveryScope) throws -> Set<String> {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return Set(try database.query("SELECT task_id FROM task_outcome_outbox") { try DeliverySQLite.text($0, 0) })
    }

    /// Lists commands eligible for confirmation or replay, in insertion order.
    /// A local stop hides the enrollment's commands without deleting them. After a study closed, a receipt lookup
    /// reads them with `afterClosure`.
    public func pendingTaskOutcomes(
        expectedScope: DeliveryScope,
        enrollment: UUID? = nil,
        excluding taskIDs: Set<String> = [],
        limit: Int = 8,
        afterClosure: Bool = false
    ) throws -> [TaskOutcomeCommand] {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        guard (1...16).contains(limit), taskIDs.allSatisfy(Self.validTaskID) else { throw JournalError.invalidConfiguration }
        return try database.transaction {
            let collection = try collectionState()
            guard afterClosure || !collection.blocksAll else {
                return []
            }
            let stops = afterClosure ? [] : collection.stoppedEnrollmentIDs.map { $0.uuidString.lowercased() }
            let stopped = String(decoding: try JSONEncoder().encode(stops), as: UTF8.self)
            let excluded = String(decoding: try JSONEncoder().encode(taskIDs.sorted()), as: UTF8.self)
            return try database.query(
                """
                \(Self.outcomeSelect)
                WHERE o.superseded = 0 AND o.discarded = 0 AND o.acknowledgement = zeroblob(68)
                    AND s.enrollment_id NOT IN (SELECT value FROM json_each(?))
                    AND s.enrollment_id = COALESCE(?, s.enrollment_id)
                    AND o.task_id NOT IN (SELECT value FROM json_each(?))
                ORDER BY o.rowid LIMIT ?
                """,
                [.text(stopped), enrollment.map { .text($0.uuidString.lowercased()) } ?? .null, .text(excluded), .integer(Int64(limit))]
            ) { try Self.readOutcomeRow($0).command }
        }
    }

    func checkPendingTaskOutcome(_ command: TaskOutcomeCommand, expectedScope: DeliveryScope, afterClosure: Bool = false) throws {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try database.transaction {
            if !afterClosure { try checkTaskEnrollment(Self.outcomeEnrollment(for: command.session)) }
            guard try requireOutcome(command).isPending else { throw JournalError.taskOutcomeConflict }
        }
    }

    func markTaskOutcomeSuperseded(_ command: TaskOutcomeCommand, expectedScope: DeliveryScope, afterClosure: Bool = false) throws {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try withOutcomeTransaction {
            if !afterClosure { try checkTaskEnrollment(Self.outcomeEnrollment(for: command.session)) }
            let stored = try requireOutcome(command)
            guard stored.acknowledgement == nil else { throw JournalError.taskOutcomeConflict }
            guard !stored.superseded else {
                return
            }
            try database.execute(
                "UPDATE task_outcome_outbox SET superseded = 1 WHERE task_id = ?",
                [.text(command.taskID)]
            )
        }
    }

    /// Removes the answers of one outcome that a closed study or a closed task never accepted. Its assignment stays listed
    /// as not sent. Call this only after the server confirmed the closure and reported that it holds no receipt.
    /// - Parameter taskClosed: Whether the server lists the task as closed. Otherwise the enrollment must be stopped.
    public func discardUnsentTaskOutcome(_ command: TaskOutcomeCommand, expectedScope: DeliveryScope, taskClosed: Bool = false) throws {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try withOutcomeTransaction {
            guard try taskClosed || collectionState().isStopped(Self.outcomeEnrollment(for: command.session)),
                  try requireOutcome(command).isPending else { throw JournalError.taskOutcomeConflict }
            try discardOutcome(taskID: command.taskID, receiptMissing: true)
        }
    }

    /// Removes the answers of a stopped enrollment that the server can never accept: those of sessions another device
    /// replaced and, after a withdrawal the server confirmed, every one without a receipt.
    public func discardRefusedTaskOutcomes(enrollment: UUID, afterWithdrawal: Bool, expectedScope: DeliveryScope) throws {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try withOutcomeTransaction {
            guard try collectionState().isStopped(enrollment) else { throw JournalError.taskOutcomeConflict }
            for id in try unacceptedOutcomeIDs(enrollment: enrollment, supersededOnly: !afterWithdrawal) {
                try discardOutcome(taskID: id, receiptMissing: false)
            }
        }
    }

    /// Whether the enrollment still has answers the server has not accepted.
    public func retainsUnacceptedTaskOutcomes(enrollment: UUID, expectedScope: DeliveryScope) throws -> Bool {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try !unacceptedOutcomeIDs(enrollment: enrollment, supersededOnly: false).isEmpty
    }

    /// Pins the confirmed consent, subject and window before returning a request.
    /// After a restart, callers can replay confirmation with the stored session, or pass
    /// nil to reuse previously pinned confirmation evidence. Call this under the account's
    /// delivery gate immediately before the send so local withdrawal can stop delivery.
    /// A server conflict asking to retry after the recorded start leaves the command pending.
    func prepareTaskOutcome(
        _ command: TaskOutcomeCommand,
        expectedScope: DeliveryScope,
        confirmed: Components.Schemas.TaskSession? = nil
    ) throws -> TaskOutcomeCommand.Request {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        return try withOutcomeTransaction {
            try checkTaskEnrollment(Self.outcomeEnrollment(for: command.session))
            let stored = try requireOutcome(command)
            guard stored.isPending else { throw JournalError.taskOutcomeConflict }
            if let confirmation = stored.confirmation {
                guard confirmed.map({ $0 == confirmation }) ?? true else { throw JournalError.taskOutcomeConflict }
            } else {
                guard let confirmed, command.matches(confirmed) else { throw JournalError.taskOutcomeConflict }
                var encoded = try JSONEncoder().encode(confirmed)
                let reserved = DeliveryJournalSchema.taskConfirmationBytes
                guard encoded.count <= reserved else { throw JournalError.taskOutcomeConflict }
                // JSON permits trailing spaces, so pinning evidence keeps the reserved BLOB size.
                encoded.append(Data(repeating: 0x20, count: reserved - encoded.count))
                try database.execute(
                    "UPDATE task_outcome_outbox SET confirmation = ? WHERE task_id = ?",
                    [.blob(encoded), .text(command.taskID)]
                )
            }
            return command.request()
        }
    }

    /// Acknowledges only a receipt that matches the retained command and confirmation.
    /// The exact command bytes and receipt ID remain durable after acknowledgement.
    func acknowledgeTaskOutcome(
        _ receipt: TaskOutcomeCommand.Receipt,
        for command: TaskOutcomeCommand,
        expectedScope: DeliveryScope,
        afterClosure: Bool = false
    ) throws {
        guard scope == expectedScope else { throw JournalError.wrongScope }
        try withOutcomeTransaction {
            if !afterClosure { try checkTaskEnrollment(Self.outcomeEnrollment(for: command.session)) }
            let stored = try requireOutcome(command)
            guard !stored.superseded, let confirmation = stored.confirmation,
                  let acknowledgement = try command.matchingAcknowledgement(receipt, confirmation: confirmation) else {
                throw JournalError.receiptConflict
            }
            if let previous = stored.acknowledgement {
                guard previous == acknowledgement else { throw JournalError.receiptConflict }
                return
            }
            try database.execute(
                "UPDATE task_outcome_outbox SET acknowledgement = ? WHERE task_id = ?",
                [.blob(acknowledgement), .text(command.taskID)]
            )
        }
    }
}


extension DeliveryJournal where Contract == TroveDeliveryContract {
    private struct OutcomeEvidence: Codable {
        enum Body: Codable {
            case completion(sha256: String)
            case failure(failedAt: Date)
        }

        let key: UUID
        let body: Body
    }

    private struct StoredOutcome {
        let command: TaskOutcomeCommand
        let confirmation: Components.Schemas.TaskSession?
        let acknowledgement: Data?
        let superseded: Bool

        var isPending: Bool { !superseded && acknowledgement == nil }
    }

    private static var outcomeSelect: String {
        """
        SELECT o.task_id, s.enrollment_id, s.content, o.command, r.content, o.confirmation, o.acknowledgement, o.superseded
        FROM task_outcome_outbox o JOIN task_session s ON s.task_id = o.task_id
        LEFT JOIN task_outcome_response r ON r.task_id = o.task_id
        """
    }

    private static func outcomeEnrollment(for session: OfflineTaskSession) throws -> UUID {
        guard validTaskID(session.assignment.id), let enrollment = UUID(uuidString: session.assignment.enrollmentId) else {
            throw DeliveryJournalError.invalidConfiguration
        }
        return enrollment
    }

    private static func normalize(_ payload: TaskOutcomeCommand.Payload) throws -> TaskOutcomeCommand.Payload {
        switch payload {
        case .completion:
            return payload
        case .failure(let failedAt):
            let date = TroveDateTranscoder()
            return .failure(failedAt: try date.decode(date.encode(failedAt)))
        }
    }

    private static func outcomeValues(for command: TaskOutcomeCommand) throws -> (OutcomeEvidence, Data?) {
        let key = command.idempotencyKey
        switch command.payload {
        case .completion(let bytes):
            guard (1...DeliveryJournalSchema.maximumPayloadBytes).contains(bytes.count),
                  TaskOutcomeCommand.ResponseEvidence(bytes) != nil else { throw DeliveryJournalError.invalidConfiguration }
            return (.init(key: key, body: .completion(sha256: TaskOutcomeCommand.digest(bytes))), bytes)
        case .failure(let failedAt):
            guard TaskOutcomeCommand.isInWindow(failedAt, session: command.session, cutoff: command.session.assignment.cutoffAt) else {
                throw DeliveryJournalError.invalidConfiguration
            }
            return (.init(key: key, body: .failure(failedAt: failedAt)), nil)
        }
    }

    private static func readOutcomeRow(_ row: OpaquePointer) throws -> StoredOutcome {
        let decoder = JSONDecoder()
        let session = try decoder.decode(OfflineTaskSession.self, from: DeliverySQLite.blob(row, 2))
        guard try session.assignment.id == DeliverySQLite.text(row, 0),
              try outcomeEnrollment(for: session).uuidString.lowercased() == DeliverySQLite.text(row, 1) else {
            throw DeliveryJournalError.corruptJournal
        }
        let evidence = try decoder.decode(OutcomeEvidence.self, from: DeliverySQLite.blob(row, 3))
        let payload: TaskOutcomeCommand.Payload
        switch evidence.body {
        case .completion(let digest):
            let bytes = try DeliverySQLite.blob(row, 4)
            guard TaskOutcomeCommand.digest(bytes) == digest else { throw DeliveryJournalError.corruptJournal }
            payload = .completion(response: bytes)
        case .failure(let failedAt):
            guard sqlite3_column_type(row, 4) == SQLITE_NULL else { throw DeliveryJournalError.corruptJournal }
            payload = .failure(failedAt: failedAt)
        }
        let command = TaskOutcomeCommand(idempotencyKey: evidence.key, session: session, payload: payload)
        let reserved = try DeliverySQLite.blob(row, 5)
        guard reserved.count == DeliveryJournalSchema.taskConfirmationBytes else { throw DeliveryJournalError.corruptJournal }
        let isUnconfirmed = reserved.allSatisfy { $0 == 0 }
        let confirmation = isUnconfirmed ? nil : try decoder.decode(Components.Schemas.TaskSession.self, from: reserved)
        let acknowledgement = try DeliverySQLite.blob(row, 6)
        let superseded = sqlite3_column_int(row, 7) == 1
        if acknowledgement == Data(repeating: 0, count: 68) {
            return .init(command: command, confirmation: confirmation, acknowledgement: nil, superseded: superseded)
        }
        guard acknowledgement.count == 68, UUID(uuidString: String(decoding: acknowledgement.prefix(36), as: UTF8.self)) != nil,
              confirmation != nil, !superseded else { throw DeliveryJournalError.corruptJournal }
        return .init(command: command, confirmation: confirmation, acknowledgement: acknowledgement, superseded: false)
    }

    private func withOutcomeTransaction<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try database.transaction(operation)
        } catch let failure as DeliverySQLite.Failure where failure.code == SQLITE_FULL {
            throw JournalError.capacityExceeded
        }
    }

    private func requireOutcome(_ command: TaskOutcomeCommand) throws -> StoredOutcome {
        guard let stored = try readOutcome(taskID: command.taskID) else { throw JournalError.unknownDelivery }
        guard stored.command == command else { throw JournalError.taskOutcomeConflict }
        return stored
    }

    private func readOutcome(taskID: String) throws -> StoredOutcome? {
        try database.query(
            "\(Self.outcomeSelect) WHERE o.task_id = ? AND o.discarded = 0", [.text(taskID)], read: Self.readOutcomeRow
        ).first
    }

    private func unacceptedOutcomeIDs(enrollment: UUID, supersededOnly: Bool) throws -> [String] {
        try database.query(
            """
            SELECT o.task_id FROM task_outcome_outbox o JOIN task_session s ON s.task_id = o.task_id
            WHERE s.enrollment_id = ? AND o.discarded = 0 AND o.acknowledgement = zeroblob(68) AND o.superseded >= ?
            """,
            [.text(enrollment.uuidString.lowercased()), .integer(supersededOnly ? 1 : 0)]
        ) { try DeliverySQLite.text($0, 0) }
    }

    /// `receiptMissing` retains the server's statement that it holds no receipt.
    private func discardOutcome(taskID: String, receiptMissing: Bool) throws {
        try database.execute("DELETE FROM task_outcome_response WHERE task_id = ?", [.text(taskID)])
        try database.execute(
            """
            UPDATE task_outcome_outbox SET discarded = ?, command = zeroblob(1),
                confirmation = zeroblob(\(DeliveryJournalSchema.taskConfirmationBytes)) WHERE task_id = ?
            """,
            [.integer(receiptMissing ? 1 : 2), .text(taskID)]
        )
    }

    private func discardedOutcomeStatus(taskID: String) throws -> TaskOutcomeStatus? {
        let statuses = try database.query(
            "SELECT superseded, discarded FROM task_outcome_outbox WHERE task_id = ? AND discarded > 0", [.text(taskID)]
        ) { row -> TaskOutcomeStatus in
            guard sqlite3_column_int(row, 0) == 0 else {
                return .rejected
            }
            return sqlite3_column_int(row, 1) == 1 ? .notSent : .unconfirmed
        }
        return statuses.first
    }
}
