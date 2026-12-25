// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPITypes


/// Sends a retained command using its original identity and bytes. The caller supplies
/// the account check used by its authenticated client. The journal retains the command and its outcome.
public struct OfflineTaskTransport: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case invalidReceipt
        case sessionSuperseded
        case rejected(status: Int)
    }

    private struct ServerSuperseded: Error {}

    /// The largest difference between device and server time that the server accepts for a recorded start.
    private static let clockTolerance: TimeInterval = 300
    private static let confirmationInterval: TimeInterval = 15

    private let client: any APIProtocol
    private let scope: DeliveryScope
    private let checkScope: @Sendable (DeliveryScope) async throws -> Void

    public init(client: any APIProtocol, scope: DeliveryScope, checkScope: @escaping @Sendable (DeliveryScope) async throws -> Void) {
        self.client = client
        self.scope = scope
        self.checkScope = checkScope
    }

    private static func check(_ confirmed: Components.Schemas.TaskSession, for pending: OfflineTaskSession, study: UUID) throws {
        let subjectSystem = "urn:trove:study:\(study.uuidString.lowercased()):participants"
        guard let enrollment = UUID(uuidString: pending.assignment.enrollmentId),
              UUID(uuidString: confirmed.id) == pending.id, confirmed.taskId == pending.assignment.id,
              UUID(uuidString: confirmed.consentId) != nil, confirmed.language == pending.language,
              confirmed.startedAt == pending.startedAt,
              confirmed.performanceWindow.start <= pending.startedAt,
              confirmed.performanceWindow.end.map({ pending.startedAt < $0 }) ?? true,
              confirmed.subjectIdentifier.system == subjectSystem,
              confirmed.subjectIdentifier.value == enrollment.uuidString.lowercased() else { throw Failure.invalidReceipt }
    }

    private static func rejection(_ status: Int, problem: Components.Responses.OperationFailure) throws -> any Error {
        if status == 409, try problem.body.applicationProblemJson.title == "Task Session Superseded" {
            return ServerSuperseded()
        }
        return Failure.rejected(status: status)
    }

    public func confirm(_ pending: OfflineTaskSession, study: UUID) async throws -> Components.Schemas.TaskSession {
        do {
            return try await confirmSession(pending, study: study)
        } catch is ServerSuperseded {
            throw Failure.sessionSuperseded
        }
    }

    /// How long a consent for the enrollment waits so that sessions already started keep their place before it.
    ///
    /// The server applies a consent at its own time. A device clock can run ahead, and a session that started before the
    /// consent on the device would then start after it on the server, which refuses its answers for good. The server
    /// confirms a session only once its own time has reached the start. A session that is refused for another reason
    /// holds nothing back, and no session holds the consent back for longer than the accepted clock difference.
    /// - Returns: The seconds until this can be asked again, or nil when the consent can be sent.
    public func startedTaskDelay(
        enrollment: UUID, study: UUID, from journal: EventDeliveryJournal, at now: Date
    ) async throws -> TimeInterval? {
        let period = now.addingTimeInterval(-Self.clockTolerance)..<now.addingTimeInterval(Self.clockTolerance)
        for session in try await journal.unconfirmedTaskSessions(enrollment: enrollment, startedIn: period, expectedScope: scope) {
            do {
                _ = try await confirm(session, study: study)
            } catch Failure.sessionSuperseded, Failure.invalidReceipt {
                continue
            } catch Failure.rejected(let status) where (400..<500).contains(status) && ![401, 408, 409, 429].contains(status) {
                continue
            } catch {
                try await checkScope(scope)
                try Task.checkCancellation()
                return max(1, min(Self.confirmationInterval, session.startedAt.timeIntervalSince(now) + Self.clockTolerance))
            }
        }
        return nil
    }

    private func confirmSession(_ pending: OfflineTaskSession, study: UUID) async throws -> Components.Schemas.TaskSession {
        let output = try await request { try await client.startTaskSession(pending.confirmation) }
        switch output {
        case .ok(let value):
            let session = try value.body.json
            try Self.check(session, for: pending, study: study)
            return session
        case .serviceUnavailable: throw Failure.rejected(status: 503)
        case let .default(status, problem):
            throw try Self.rejection(status, problem: problem)
        }
    }

    /// Confirms and sends one retained outcome under the caller's current account delivery gate.
    /// A superseded session is recorded as terminal. Other failures leave the exact command pending.
    public func deliver(
        _ command: TaskOutcomeCommand, study: UUID, from journal: EventDeliveryJournal
    ) async throws -> TaskOutcomeCommand.Receipt {
        try await journal.checkPendingTaskOutcome(command, expectedScope: scope)
        do {
            let confirmed = try await confirmSession(command.session, study: study)
            let prepared = try await journal.prepareTaskOutcome(command, expectedScope: scope, confirmed: confirmed)
            let receipt = try await send(prepared)
            try await journal.acknowledgeTaskOutcome(receipt, for: command, expectedScope: scope)
            return receipt
        } catch is ServerSuperseded {
            try await journal.markTaskOutcomeSuperseded(command, expectedScope: scope)
            throw Failure.sessionSuperseded
        }
    }

    /// Reconciles a retained outcome with a terminal occurrence without sending its response body again.
    /// The caller holds the same current-account delivery gate as for `deliver`.
    public func recoverReceipt(
        for command: TaskOutcomeCommand, from journal: EventDeliveryJournal
    ) async throws -> TaskOutcomeCommand.Receipt? {
        try await journal.checkPendingTaskOutcome(command, expectedScope: scope)
        let output = try await request {
            try await client.getParticipantTaskReceipt(.init(
                path: .init(taskId: command.taskID),
                headers: .init(ifMatch: command.sessionTag, idempotencyKey: command.idempotencyKey.uuidString.lowercased())
            ))
        }
        switch output {
        case .ok(let value):
            let receipt: TaskOutcomeCommand.Receipt
            switch try value.body.json {
            case .TaskCompletionReceipt(let completion): receipt = .completion(completion)
            case .TaskFailureReceipt(let failure): receipt = .failure(failure)
            }
            try await journal.acknowledgeTaskOutcome(receipt, for: command, expectedScope: scope)
            return receipt
        case .default(404, _), .default(412, _):
            return nil
        case let .default(status, problem):
            let rejection = try Self.rejection(status, problem: problem)
            if rejection is ServerSuperseded {
                try await journal.markTaskOutcomeSuperseded(command, expectedScope: scope)
                throw Failure.sessionSuperseded
            }
            throw rejection
        }
    }

    private func send(_ prepared: TaskOutcomeCommand.Request) async throws -> TaskOutcomeCommand.Receipt {
        switch prepared {
        case .completion(let input):
            let outcome = try await request { try await client.completeParticipantTask(input) }
            switch outcome {
            case .ok(let value): return try .completion(value.body.json)
            case .serviceUnavailable: throw Failure.rejected(status: 503)
            case let .default(status, problem): throw try Self.rejection(status, problem: problem)
            }
        case .failure(let input):
            let outcome = try await request { try await client.failParticipantTask(input) }
            switch outcome {
            case .ok(let value): return try .failure(value.body.json)
            case .serviceUnavailable: throw Failure.rejected(status: 503)
            case let .default(status, problem): throw try Self.rejection(status, problem: problem)
            }
        }
    }

    private func request<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await checkScope(scope)
        let result = try await operation()
        try await checkScope(scope)
        return result
    }
}
