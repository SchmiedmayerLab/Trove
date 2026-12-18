// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import TroveAPIServer


enum StudyLifecycleTag {
    static func make(studyID: UUID, version: Int64) -> String {
        "\"study-\(studyID.uuidString.lowercased())-lifecycle-v\(version)\""
    }

    static func parse(_ value: String, studyID: UUID) throws -> Int64 {
        let prefix = "\"study-\(studyID.uuidString.lowercased())-lifecycle-v"
        guard value.hasPrefix(prefix), value.hasSuffix("\"") else {
            throw ServerError.badRequest("If-Match must contain the lifecycle state tag of this study")
        }
        let digits = value.dropFirst(prefix.count).dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }), let version = Int64(digits), version > 0,
              String(version) == digits else {
            throw ServerError.badRequest("If-Match must contain a positive lifecycle version")
        }
        return version
    }
}


extension StudyService {
    struct LifecycleCommand: Sendable {
        let command: StudyLifecycle.Command
        let reason: String
        let policyReference: String?
        let expectedVersion: Int64
        let commandID: UUID
    }

    struct LifecycleReceipt: Sendable {
        let transition: StudyLifecycle.Transition
        let state: StudyLifecycle
        let replayed: Bool
    }

    struct LifecycleHistory: Sendable {
        let state: StudyLifecycle
        let transitions: [StudyLifecycle.Transition]
        let nextBefore: Int64?
    }

    /// Records one transition. The lifecycle row is the only lock it takes, so it never waits on a study-row lock that
    /// participant work could be queued behind.
    func transitionLifecycle(studyID: UUID, _ input: LifecycleCommand) async throws -> LifecycleReceipt {
        guard (1...2000).contains(input.reason.count), !input.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              input.policyReference.map({ (1...512).contains($0.count) }) ?? true else {
            throw ServerError.badRequest("Provide a reason of 1 to 2000 characters and a policy reference of at most 512")
        }
        let access = try await authorizationService.delegation.prepare(.apply, operation: .publish)
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let study = try await Study.find(studyID, on: transaction) else {
                throw ServerError.notFound(resource: "Study", identifier: studyID.uuidString)
            }
            let context = try await self.authorizationService.delegation.recheck(access, stage: .apply, study: study, on: transaction)
            guard try await PublishedStudy.query(on: transaction).filter(\.$study.$id == studyID).count() > 0 else {
                throw ServerError.conflict("Only a published study has a lifecycle")
            }
            let current = try await StudyLifecycle.current(studyID: studyID, on: transaction, lock: .update, requireStored: true)
            if let existing = try await Self.transition(studyID: studyID, commandID: input.commandID, on: transaction) {
                guard existing.command == input.command, existing.reason == input.reason,
                      existing.policyReference == input.policyReference, existing.version == input.expectedVersion + 1 else {
                    throw ServerError.conflict("The Idempotency-Key was used for a different lifecycle command")
                }
                return LifecycleReceipt(transition: existing, state: current, replayed: true)
            }
            guard current.version == input.expectedVersion else {
                throw ServerError.preconditionFailed("The study lifecycle changed; reload it before applying this command")
            }
            let transition = try await Self.apply(input, to: current, studyID: studyID, on: transaction)
            try await AuditRepository.recordMutation(AuditEvent(
                context: context,
                action: .studyLifecycleChanged,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: transition.id, version: "\(transition.version)/\(input.command.rawValue)")
            ), on: transaction)
            return LifecycleReceipt(
                transition: transition,
                state: try await StudyLifecycle.current(studyID: studyID, on: transaction, lock: .update),
                replayed: false
            )
        }
    }

    func lifecycleHistory(studyID: UUID, before: Int64?, limit: Int) async throws -> LifecycleHistory {
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid lifecycle page size") }
        let access = try await authorizationService.delegation.prepare(.disclosure, operation: .inspect)
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            guard let study = try await Study.find(studyID, on: transaction) else {
                throw ServerError.notFound(resource: "Study", identifier: studyID.uuidString)
            }
            _ = try await self.authorizationService.delegation.recheck(access, stage: .disclosure, study: study, on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let state = try await StudyLifecycle.current(studyID: studyID, on: transaction)
            let rows = try await sql.raw("""
                SELECT * FROM study_lifecycle_transitions WHERE study_id = \(bind: studyID)
                    AND version < \(bind: before ?? Int64.max) ORDER BY version DESC LIMIT \(bind: limit + 1)
                """)
                .all()
            let transitions = try rows.prefix(limit).map(Self.transition(row:))
            return LifecycleHistory(state: state, transitions: transitions, nextBefore: rows.count > limit ? transitions.last?.version : nil)
        }
    }
}


extension StudyService {
    /// Stores the next state and appends its transition; the caller holds the lifecycle row lock.
    private static func apply(
        _ input: LifecycleCommand, to current: StudyLifecycle, studyID: UUID, on transaction: any Database
    ) async throws -> StudyLifecycle.Transition {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let now = Date()
        let state = try current.applying(input.command, at: now)
        let rows = try await sql.raw("""
            UPDATE study_lifecycles SET version = \(bind: state.version), recruitment_closed_at = \(bind: state.recruitmentClosedAt),
                paused_at = \(bind: state.pausedAt), data_collection_closed_at = \(bind: state.dataCollectionClosedAt),
                archived_at = \(bind: state.archivedAt)
            WHERE study_id = \(bind: studyID) AND version = \(bind: current.version)
            RETURNING version
            """)
            .all()
        guard rows.count == 1 else { throw ServerError.preconditionFailed("The study lifecycle changed") }
        let id = UUID()
        try await sql.raw("""
            INSERT INTO study_lifecycle_transitions (id, study_id, version, command, reason, policy_reference, command_id, occurred_at)
            VALUES (\(bind: id), \(bind: studyID), \(bind: state.version), \(bind: input.command.rawValue),
                \(bind: input.reason), \(bind: input.policyReference), \(bind: input.commandID), \(bind: now))
            """)
            .run()
        // Return the stored row, so the first response and every retry carry the same database precision.
        guard let stored = try await transition(studyID: studyID, commandID: input.commandID, on: transaction) else {
            throw ServerError.unexpectedError
        }
        return stored
    }

    private static func transition(studyID: UUID, commandID: UUID, on transaction: any Database) async throws -> StudyLifecycle.Transition? {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return try await sql.raw("""
            SELECT * FROM study_lifecycle_transitions WHERE study_id = \(bind: studyID) AND command_id = \(bind: commandID)
            """)
            .first()
            .map(transition(row:))
    }

    private static func transition(row: any SQLRow) throws -> StudyLifecycle.Transition {
        guard let command = StudyLifecycle.Command(rawValue: try row.decode(column: "command", as: String.self)) else {
            throw ServerError.unexpectedError
        }
        return try .init(
            id: row.decode(column: "id", as: UUID.self),
            version: row.decode(column: "version", as: Int64.self),
            command: command,
            reason: row.decode(column: "reason", as: String.self),
            policyReference: row.decode(column: "policy_reference", as: String?.self),
            commandID: row.decode(column: "command_id", as: UUID.self),
            occurredAt: row.decode(column: "occurred_at", as: Date.self)
        )
    }
}
