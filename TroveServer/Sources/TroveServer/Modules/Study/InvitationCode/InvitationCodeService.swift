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


final class InvitationCodeService: Module, @unchecked Sendable {
    @Dependency(InvitationCodeRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService

    private static func generateCode() -> String {
        let characters = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        let raw = (0..<8).compactMap { _ in characters.randomElement() }
        return "\(String(raw[0..<4]))-\(String(raw[4..<8]))"
    }

    /// A redemption is versioned by its enrollment.
    private static func record(
        _ action: AuditEvent.Action, code: UUID, study: Study, context: AuditEvent.Context, on transaction: any Database, version: String? = nil
    ) async throws {
        try await AuditRepository.recordMutation(.init(
            context: context,
            action: action,
            scope: .study(studyID: study.requireId(), groupID: study.$group.id),
            target: .init(id: code, version: version)
        ), on: transaction)
    }

    func listCodes(studyId: UUID) async throws -> [InvitationCode] {
        try await authorizationService.checkResearcherHasStudyEditAccess(studyId)
        return try await repository.listByStudyId(studyId)
    }

    func createCodes(studyId: UUID, count: Int, expiresAt: Date?) async throws -> [InvitationCode] {
        let study = try await authorizationService.checkResearcherHasStudyEditAccess(studyId)
        let actor = try AuthContext.requireCurrent().auditContext.actor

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
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            try await AuthorizationService.requireStudyEditAccess(study, of: actor, on: transaction)
            return try await self.repository.create(generated, on: transaction)
        }
    }

    func deleteCode(studyId: UUID, codeId: UUID) async throws {
        let study = try await authorizationService.checkResearcherHasStudyEditAccess(studyId)
        let context = try AuthContext.requireCurrent().auditContext
        try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            try await AuthorizationService.requireStudyEditAccess(study, of: context.actor, on: transaction)
            guard let code = try await self.repository.lock(id: codeId, studyId: studyId, on: transaction) else {
                throw ServerError.notFound(resource: "InvitationCode", identifier: codeId.uuidString)
            }
            guard code.enrollment == nil else {
                throw ServerError.conflict("Cannot delete an invitation code that has already been redeemed")
            }
            guard code.retiredAt == nil else {
                throw ServerError.notFound(resource: "InvitationCode", identifier: codeId.uuidString)
            }
            try await self.repository.retire(code, on: transaction)
            try await Self.record(.invitationCodeDeleted, code: codeId, study: study, context: context, on: transaction)
        }
    }

    /// Locks a code that is neither used, deleted nor expired. The caller creates the enrollment and then calls `redeem`.
    func lockAvailable(_ code: String, studyId: UUID, on transaction: any Database) async throws -> InvitationCode {
        guard let invitationCode = try await repository.lock(code: code, studyId: studyId, on: transaction),
              invitationCode.retiredAt == nil, invitationCode.enrollment == nil,
              invitationCode.expiresAt.map({ $0 > Date() }) ?? true else {
            throw ServerError.badRequest("Invalid or expired invitation code")
        }
        return invitationCode
    }

    func redeem(
        _ code: InvitationCode, for enrollment: Enrollment, study: Study, context: AuditEvent.Context, on transaction: any Database
    ) async throws {
        try await repository.retire(code, on: transaction)
        try await Self.record(
            .invitationCodeRedeemed,
            code: code.requireId(),
            study: study,
            context: context,
            on: transaction,
            version: enrollment.requireId().uuidString.lowercased()
        )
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
