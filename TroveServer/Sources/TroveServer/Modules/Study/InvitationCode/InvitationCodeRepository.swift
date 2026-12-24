//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove
import SQLKit


final class InvitationCodeRepository: Module, Sendable {
    let database: any Database

    init(database: any Database) {
        self.database = database
    }

    /// Every available and redeemed code of the study. Deleted codes are not listed.
    func listByStudyId(_ studyId: UUID) async throws -> [InvitationCode] {
        try await InvitationCode.query(on: database)
            .filter(\.$study.$id == studyId)
            .with(\.$enrollment)
            .all()
            .filter { $0.retiredAt == nil || $0.enrollment != nil }
    }

    func codeExists(_ code: String) async throws -> Bool {
        try await InvitationCode.query(on: database)
            .filter(\.$credentialVerifier == InvitationCode.verifier(code))
            .count() > 0
    }

    func create(_ codes: [InvitationCode], on transaction: any Database) async throws -> [InvitationCode] {
        for code in codes {
            try await code.save(on: transaction)
        }
        return codes
    }

    /// Deletion and redemption lock the code before they check its use, so only one of them retires it.
    func lock(id: UUID, studyId: UUID, on transaction: any Database) async throws -> InvitationCode? {
        try await lock("id = \(bind: id) AND study_id = \(bind: studyId)", on: transaction)
    }

    func lock(code: String, studyId: UUID, on transaction: any Database) async throws -> InvitationCode? {
        try await lock("""
            credential_verifier = \(bind: RedactedSQLBind(value: InvitationCode.verifier(code))) AND study_id = \(bind: studyId)
            """, on: transaction)
    }

    private func lock(_ condition: SQLQueryString, on transaction: any Database) async throws -> InvitationCode? {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let row = sql.dialect.name == "sqlite"
            ? try await sql.raw("UPDATE invitation_codes SET id = id WHERE \(condition) RETURNING id").first()
            : try await sql.raw("SELECT id FROM invitation_codes WHERE \(condition) FOR UPDATE").first()
        guard let row else {
            return nil
        }
        return try await InvitationCode.query(on: transaction)
            .filter(\.$id == row.decode(column: "id", as: UUID.self))
            .with(\.$enrollment)
            .first()
    }

    /// Erases the code and keeps its row, so that neither the code nor its identity can be used again.
    func retire(_ code: InvitationCode, on transaction: any Database) async throws {
        code.code = nil
        code.retiredAt = Date()
        try await code.save(on: transaction)
    }
}
