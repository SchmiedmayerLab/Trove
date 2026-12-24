// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import TroveAPIServer


extension ConsentService {
    func taskReceipt(task: String, session: UUID, command: UUID) async throws -> Components.Schemas.TaskOutcomeReceipt {
        let owner = try await owner(of: task)
        return try await withTask(owner, access: .disclosure) { store in
            let confirmed = try await TaskReceiptTransaction.requireSession(task: task, id: session, store: store)
            try await TaskOutcomeProjection.requireUnambiguous(
                in: "FROM task_occurrences t \(TaskOutcomeProjection.joins) WHERE t.id = \(bind: task)",
                on: store.sql
            )
            let result: (id: String, receipt: Components.Schemas.TaskOutcomeReceipt)
            if let completion = try await TaskReceiptTransaction.storedCompletion(task: task, session: confirmed, command: command, store: store) {
                result = (completion.id, .TaskCompletionReceipt(completion))
            } else if let failure = try await Self.storedFailure(task: task, session: session, command: command, store: store) {
                result = (failure.id, .TaskFailureReceipt(failure))
            } else {
                throw ServerError.notFound("Task receipt not found")
            }
            try await TaskReceiptTransaction.disclose(result.id.requireId(), store: store)
            try TaskReceiptTransaction.requireUnexpiredEnrollment(store, at: TaskClock.now())
            return result.receipt
        }
    }
}


extension Controller {
    func getParticipantTaskReceipt(_ input: Operations.GetParticipantTaskReceipt.Input) async throws
        -> Operations.GetParticipantTaskReceipt.Output {
        _ = try AuthContext.checkIsParticipant()
        let session = try Self.requireTaskSessionID(from: input.headers.ifMatch)
        let receipt = try await consentService.taskReceipt(
            task: input.path.taskId, session: session, command: input.headers.idempotencyKey.requireId()
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(receipt)))
    }
}
