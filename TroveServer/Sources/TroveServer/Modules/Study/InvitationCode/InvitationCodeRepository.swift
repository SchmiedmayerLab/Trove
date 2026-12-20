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
    struct Retirement: Equatable, Sendable {
        let request: RecoveryInvitationCode
        let effect: RecoveryInvitationCodeEffect
    }

    let database: any Database

    init(database: any Database) {
        self.database = database
    }

    func listByStudyId(_ studyId: UUID, on transaction: any Database) async throws -> [InvitationCode] {
        try await InvitationCode.query(on: transaction)
            .filter(\.$study.$id == studyId)
            .filter(.custom(SQLRaw("""
                NOT EXISTS (SELECT 1 FROM invitation_code_retirements r WHERE r.id = invitation_codes.id AND
                    (r.enrollment_id IS NULL OR NOT EXISTS (SELECT 1 FROM enrollments e WHERE e.id = r.enrollment_id
                        AND e.invitation_code_id = invitation_codes.id)))
                """)))
            .with(\.$enrollment)
            .all()
    }

    func codeExists(_ code: String) async throws -> Bool {
        guard let sql = database as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        return try await Self.verifierExists(InvitationCode.verifier(code), on: sql)
    }

    func find(id: UUID, studyId: UUID) async throws -> InvitationCode? {
        try await Self.find(id: id, studyId: studyId, on: database)
    }

    func create(_ codes: [InvitationCode], on transaction: any Database) async throws -> [InvitationCode] {
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction, let study = codes.first?.$study.id,
              codes.allSatisfy({ $0.$study.id == study }) else { throw RecoveryGateError.invalid }
        // A missing historical code has no retained verifier to compare against a new randomly generated one.
        guard try await sql.raw("""
            SELECT id FROM invitation_code_retirements WHERE study_id = \(bind: study) AND credential_verifier IS NULL LIMIT 1
            """)
            .all().isEmpty else { throw GroupService.recoveryUnavailable }
        // Stable order for concurrent batches, including different studies. The lock spans only SQL.
        for code in codes.sorted(by: { $0.credentialVerifier < $1.credentialVerifier }) {
            guard code.credentialVerifier == InvitationCode.verifier(code.code) else { throw RecoveryGateError.mismatch }
            try await Self.lockVerifier(code.credentialVerifier, on: sql)
            guard try await !Self.verifierExists(code.credentialVerifier, on: sql) else { throw ServerError.conflict("Retry code creation") }
            let id = code.id ?? UUID()
            guard try await Self.retirement(id, on: transaction) == nil else { throw RecoveryGateError.mismatch }
            code.id = id
            try await code.save(on: transaction)
        }
        return codes
    }

    /// Discover the exact opaque incarnation. No admission decision is made until the locked read.
    func find(code: String, studyId: UUID) async throws -> InvitationCode? {
        guard let sql = database as? any SQLDatabase, let id = try await sql.raw("""
            SELECT id FROM invitation_codes WHERE credential_verifier = \(bind: RedactedSQLBind(value: InvitationCode.verifier(code)))
                AND study_id = \(bind: studyId)
            """)
            .first(decodingColumn: "id", as: UUID.self) else { return nil }
        // A retired verifier can locate the pending restriction. Only the actual unretired credential can pass the locked check.
        return try await InvitationCode.find(id, on: database)
    }
}


extension InvitationCodeRepository {
    private static func lockVerifier(_ verifier: String, on sql: any SQLDatabase) async throws {
        if sql.dialect.name == "postgresql" {
            try await TeamRows.requireReadCommitted(on: sql)
            let key = "trove-invitation-code:" + verifier
            try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(\(bind: RedactedSQLBind(value: key)), 0))
                """)
                .run()
        }
    }

    private static func verifierExists(_ verifier: String, on sql: any SQLDatabase) async throws -> Bool {
        try await !sql.raw("""
            SELECT id FROM invitation_codes WHERE credential_verifier = \(bind: RedactedSQLBind(value: verifier))
            UNION ALL
            SELECT id FROM invitation_code_retirements WHERE credential_verifier = \(bind: RedactedSQLBind(value: verifier)) LIMIT 1
            """)
            .all().isEmpty
    }

    static func hasRetiredEnrollment(participant: UUID, study: UUID, principal: UUID?, on database: any Database) async throws -> Bool {
        guard let sql = database as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        return try await !sql.raw("""
            SELECT id FROM invitation_code_retirements WHERE study_id = \(bind: study)
                AND (participant_id = \(bind: participant) OR redemption_principal_id = \(bind: principal)) LIMIT 1
            """)
            .all().isEmpty
    }

    static func hasRetiredPrincipal(study: UUID, on database: any Database) async throws -> Bool {
        guard let sql = database as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        return try await !sql.raw("""
            SELECT id FROM invitation_code_retirements WHERE study_id = \(bind: study) AND redemption_principal_id IS NOT NULL LIMIT 1
            """)
            .all().isEmpty
    }

    static func find(id: UUID, studyId: UUID, on database: any Database) async throws -> InvitationCode? {
        try await InvitationCode.query(on: database)
            .filter(\.$id == id)
            .filter(\.$study.$id == studyId)
            .with(\.$enrollment)
            .first()
    }

    /// Deletion and redemption take the identical native code lock before checking use, expiry and retirement.
    static func lock(id: UUID, study: UUID, on transaction: any Database) async throws -> InvitationCode? {
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction else { throw RecoveryGateError.invalid }
        if sql.dialect.name == "sqlite" {
            try await sql.raw("UPDATE invitation_codes SET id = id WHERE id = \(bind: id) AND study_id = \(bind: study)").run()
        } else {
            _ = try await sql.raw("SELECT id FROM invitation_codes WHERE id = \(bind: id) AND study_id = \(bind: study) FOR UPDATE").first()
        }
        return try await find(id: id, studyId: study, on: transaction)
    }

    static func retirement(_ id: UUID, on database: any Database) async throws -> Retirement? {
        guard let sql = database as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        guard let row = try await sql.raw("""
            SELECT study_id, enrollment_id, participant_id, redemption_principal_id, credential_verifier, request, effect
            FROM invitation_code_retirements WHERE id = \(bind: id)
            """)
            .first() else {
            return nil
        }
        let request = try RecoveryJournalEncoding.decode(RecoveryInvitationCode.self, from: row.decode(column: "request", as: Data.self))
        let effect = try RecoveryJournalEncoding.decode(RecoveryInvitationCodeEffect.self, from: row.decode(column: "effect", as: Data.self))
        try request.validate(journal: false)
        try effect.validate(request)
        let verifier = try row.decode(column: "credential_verifier", as: String?.self)
        let redemptionPrincipal = request.redemption == nil ? nil : request.principalID
        guard request.codeID == id, request.studyID == (try row.decode(column: "study_id", as: UUID.self)),
              request.redemption?.enrollmentID == (try row.decode(column: "enrollment_id", as: UUID?.self)),
              request.redemption?.participantID == (try row.decode(column: "participant_id", as: UUID?.self)),
              redemptionPrincipal == (try row.decode(column: "redemption_principal_id", as: UUID?.self)),
              verifier.map({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true else {
            throw RecoveryGateError.mismatch
        }
        if let code = try await Self.find(id: id, studyId: request.studyID, on: database) {
            guard verifier == code.credentialVerifier, code.code == InvitationCode.retiredMarker(id),
                  code.enrollment.map({ enrollment in
                      enrollment.id == request.redemption?.enrollmentID && enrollment.$participant.id == request.redemption?.participantID
                          && enrollment.$study.id == request.studyID
                  }) ?? true else { throw RecoveryGateError.mismatch }
        }
        return .init(request: request, effect: effect)
    }

    static func retire(_ request: RecoveryInvitationCode, effect: RecoveryInvitationCodeEffect, on transaction: any Database) async throws {
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction else { throw RecoveryGateError.invalid }
        try request.validate(journal: false)
        try effect.validate(request)
        let code = try await Self.lock(id: request.codeID, study: request.studyID, on: transaction)
        let verifier = code?.credentialVerifier
        if let code, let verifier {
            guard verifier == InvitationCode.verifier(code.code), code.code != InvitationCode.retiredMarker(request.codeID),
                  code.enrollment.map({ enrollment in
                      enrollment.id == request.redemption?.enrollmentID && enrollment.$participant.id == request.redemption?.participantID
                          && enrollment.$study.id == request.studyID
                  }) ?? true,
                  try await RecoveryInvitationCode.codeCreation(request.codeID, on: transaction) == request.createdAtMicroseconds else {
                throw RecoveryGateError.mismatch
            }
            try await lockVerifier(verifier, on: sql)
        }
        try await sql.raw("""
            INSERT INTO invitation_code_retirements (id, study_id, enrollment_id, participant_id,
                redemption_principal_id, credential_verifier, request, effect)
            VALUES (\(bind: request.codeID), \(bind: request.studyID), \(bind: request.redemption?.enrollmentID),
                \(bind: request.redemption?.participantID), \(bind: request.redemption == nil ? nil : request.principalID),
                \(bind: RedactedSQLBind(value: verifier)),
                \(bind: RecoveryJournalEncoding.encode(request)), \(bind: RecoveryJournalEncoding.encode(effect)))
            """)
            .run()
        if code != nil {
            // Preserve enrollment identity and the uniqueness verifier while erasing retired plaintext.
            try await sql.raw("""
                UPDATE invitation_codes SET code = \(bind: InvitationCode.retiredMarker(request.codeID)) WHERE id = \(bind: request.codeID)
                """)
                .run()
        }
    }
}
