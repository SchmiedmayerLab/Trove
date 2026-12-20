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


final class InvitationCodeService: Module, @unchecked Sendable {
    @Dependency(InvitationCodeRepository.self) var repository
    @Dependency(EnrollmentRepository.self) var enrollmentRepository
    @Dependency(ConsentRepository.self) var consentRepository

    let recovery: RecoveryMembershipMode

    init(recovery: RecoveryMembershipMode = .inactive) {
        self.recovery = recovery
    }

    private static func generateCode() -> String {
        let characters = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        let raw = (0..<8).compactMap { _ in characters.randomElement() }
        return "\(String(raw[0..<4]))-\(String(raw[4..<8]))"
    }

    static func authorizeEditor(_ study: Study, actor: AuditActor, on transaction: any Database) async throws {
        guard try await TeamRows.lock(study.$group.id, on: transaction) != nil else { throw RecoveryGateError.missingTarget }
        let current = try await lockStudy(study, on: transaction)
        try await AuthorizationService.requireStudyEditAuthority(current, of: actor, on: transaction)
    }

    static func lockStudy(_ study: Study, on transaction: any Database) async throws -> Study {
        let id = try study.requireID()
        guard let sql = transaction as? any SQLDatabase, transaction.inTransaction else { throw RecoveryGateError.invalid }
        if sql.dialect.name == "sqlite" {
            try await sql.raw("UPDATE studies SET id = id WHERE id = \(bind: id)").run()
        } else {
            _ = try await sql.raw("SELECT id FROM studies WHERE id = \(bind: id) FOR SHARE").first()
        }
        guard let current = try await Study.find(id, on: transaction), current.$group.id == study.$group.id else {
            throw RecoveryGateError.missingTarget
        }
        return current
    }

    func listCodes(studyId: UUID) async throws -> [InvitationCode] {
        let context = try AuthContext.checkIsResearcher().auditContext
        let study = try await study(studyId)
        return try await studyEffect(study, writing: false) { transaction in
            try await Self.authorizeEditor(study, actor: context.actor, on: transaction)
            return try await self.repository.listByStudyId(studyId, on: transaction)
        }
    }

    func createCodes(studyId: UUID, count: Int, expiresAt: Date?) async throws -> [InvitationCode] {
        let actor = try AuthContext.checkIsResearcher().auditContext.actor
        let study = try await study(studyId)
        try await AuthorizationService.requireStudyEditAuthority(study, of: actor, on: repository.database)

        guard (1...50).contains(count) else {
            throw ServerError.badRequest("Count must be between 1 and 50")
        }

        if let expiresAt, expiresAt <= Date() {
            throw ServerError.badRequest("Expiration date must be in the future")
        }

        var codes: [InvitationCode] = []
        var generatedCodes: Set<String> = []

        for _ in 0..<count {
            let code = try await generateUniqueCode(excluding: &generatedCodes)
            codes.append(InvitationCode(
                studyId: studyId,
                code: code,
                expiresAt: expiresAt
            ))
        }

        let generated = codes
        return try await studyEffect(study, writing: false) { transaction in
            try await Self.authorizeEditor(study, actor: actor, on: transaction)
            return try await self.repository.create(generated, on: transaction)
        }
    }

    func deleteCode(studyId: UUID, codeId: UUID) async throws {
        let context = try AuthContext.checkIsResearcher().auditContext
        let study = try await study(studyId)
        _ = try await retire(.init(study: study, codeID: codeId, context: context, redemption: nil, presentedCode: nil))
    }

    func redeem(
        _ code: String, study: Study, participantID: UUID, published: PublishedStudy, context: AuditEvent.Context
    ) async throws -> Enrollment {
        let studyID = try study.requireID()
        guard let invitationCode = try await repository.find(code: code, studyId: studyID) else {
            throw ServerError.badRequest("Invalid or expired invitation code")
        }
        let command = try CodeCommand(
            study: study,
            codeID: invitationCode.requireID(),
            context: context,
            redemption: .init(participantID: participantID, enrollmentID: UUID(), publicationID: published.requireID(), revision: published.revision),
            presentedCode: code
        )
        guard let enrollment = try await retire(command) else { throw RecoveryGateError.mismatch }
        return enrollment
    }

    func study(_ id: UUID) async throws -> Study {
        guard let study = try await Study.find(id, on: repository.database) else {
            throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
        }
        return study
    }

    func studyEffect<Value: Sendable>(
        _ study: Study, writing: Bool, perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        let key = try RecoveryScopeID.study(team: study.$group.id, study: study.requireID())
        do {
            if case .active(let runtime) = recovery {
                return try await runtime.gates.effect(RecoveryGateScopes(read: writing ? [] : [key], write: writing ? [key] : []), perform: perform)
            }
            return try await repository.database.transaction { transaction in
                try await TeamRows.useReadCommitted(on: transaction)
                guard let sql = transaction as? any SQLDatabase, try await RecoveryWithdrawal.inactive(on: sql) else {
                    throw RecoveryGateError.inactive
                }
                return try await perform(transaction)
            }
        } catch is RecoveryGateError {
            throw GroupService.recoveryUnavailable
        }
    }

    private func generateUniqueCode(excluding batchCodes: inout Set<String>) async throws -> String {
        for _ in 0..<10 {
            let code = Self.generateCode()
            guard batchCodes.insert(code).inserted else {
                continue
            }
            if try await repository.codeExists(code) {
                batchCodes.remove(code)
                continue
            }
            return code
        }
        throw ServerError.internalServerError("Failed to generate a unique invitation code")
    }
}
