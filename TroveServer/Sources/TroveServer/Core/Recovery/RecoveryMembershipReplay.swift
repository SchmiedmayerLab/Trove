// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Operator-only, on an isolated physical restore. The caller must independently qualify the checkpoint,
/// fence external writers throughout, and supply the trusted ordered result digests through the frozen tip.
/// Each result commits to its reservation. Never derive this evidence from the restore or journal listing.
struct RecoveryMembershipReplay: Sendable {
    private struct ReplayState: Sendable {
        let apply: Bool
        let lastReceipted: [UUID: UInt64]
        let omitted: [UUID: RecoveryOmittedPI]
        let omittedEnrollments: [UUID: RecoveryOmittedEnrollment]
    }

    private struct RedemptionIdentity: Hashable {
        let id: UUID
        let study: UUID
    }

    private struct InvitationHistory {
        var codes = Set<UUID>()
        var enrollments = Set<UUID>()
        var owners = Set<RedemptionIdentity>()
        var principals = Set<RedemptionIdentity>()
    }

    private static let actor = AuditActor(issuer: "urn:trove:recovery", subject: "membership-replay")

    let gates: RecoveryGateRepository
    let store: any RecoveryJournalStore
    let epochStarts: [RecoveryJournal.EpochStart]
    let principal: RecoveryMembershipRuntime.PrincipalResolver
    /// Independently verified current authorizations by connection. Never derive these from the restored rows.
    var verifiedProviderLinks: [UUID: RecoveryProviderLink.VerifiedAuthorization] = [:]

    /// Independently verified principal bindings for sessions without any native transfer at the checkpoint.
    var verifiedBrowserSessions: [RecoveryBrowserSession: StudyExportBrowserDownloads.Session] = [:]

    private static func verifySuccessor(
        _ replacement: RecoveryStudyGrantEffect.Replacement?, revoked: Set<UUID>, audits: inout Set<UUID>, successors: inout Set<UUID>
    ) throws {
        guard let replacement else {
            return
        }
        guard audits.insert(replacement.auditID).inserted, successors.insert(replacement.grantID).inserted,
              !revoked.contains(replacement.grantID) else { throw RecoveryJournalError.invalidRecord }
    }

    private static func verifyRetiredCode(
        _ operation: RecoveryRestriction,
        outcome: RecoveryJournalResult.Outcome,
        history: inout InvitationHistory,
        withdrawn: Set<UUID>,
        audits: inout Set<UUID>
    ) throws {
        guard case .invitationCodeRetired(let effect) = outcome else {
            return
        }
        guard case .invitationCode(let request) = operation,
              history.codes.insert(request.codeID).inserted, audits.insert(effect.auditID).inserted else {
            throw RecoveryJournalError.invalidRecord
        }
        if let redemption = request.redemption {
            guard let principal = request.principalID, !withdrawn.contains(redemption.enrollmentID),
                  history.enrollments.insert(redemption.enrollmentID).inserted,
                  history.owners.insert(.init(id: redemption.participantID, study: request.studyID)).inserted,
                  history.principals.insert(.init(id: principal, study: request.studyID)).inserted else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }

    private static func verifyDelegation(
        _ operation: RecoveryRestriction, outcome: RecoveryJournalResult.Outcome, revoked: inout Set<UUID>, audits: inout Set<UUID>
    ) throws {
        guard case .delegationRevoked(let effect) = outcome else {
            return
        }
        guard case .delegation(let request) = operation,
              revoked.insert(request.delegationID).inserted, audits.insert(effect.auditID).inserted else {
            throw RecoveryJournalError.invalidRecord
        }
    }

    func replay(sealedCut: UInt64, resultDigests: [Data]) async throws {
        let history = try await verify(sealedCut: sealedCut, resultDigests: resultDigests)
        try await gates.transaction { transaction, sql in
            let prefix = try await lockRestore(on: sql)
            guard prefix >= sealedCut, prefix <= history.tip else { throw RecoveryGateError.mismatch }
            let lastReceipted = try await verifyReceiptedPrefix(history, prefix: prefix, sealedCut: sealedCut, on: transaction, sql: sql)
            var omitted: [UUID: RecoveryOmittedPI] = [:]
            var omittedEnrollments: [UUID: RecoveryOmittedEnrollment] = [:]
            for entry in history.entries.dropFirst(Int(sealedCut)) {
                try Task.checkCancellation()
                guard let result = entry.result else { throw RecoveryGateError.pending }
                let insert = result.sequence > prefix
                let operation = entry.reservation.operation
                if insert, case .artifactDiscarded = result.outcome {
                    try await receipt(entry.reservation, result, insert: true, on: sql)
                }
                let state = ReplayState(apply: insert, lastReceipted: lastReceipted, omitted: omitted, omittedEnrollments: omittedEnrollments)
                let enrollment = try await applyRestriction(operation, result: result, state: state, on: transaction)
                if let enrollment, let redemption = enrollment.request.redemption {
                    guard omittedEnrollments.updateValue(enrollment, forKey: redemption.enrollmentID) == nil else {
                        throw RecoveryGateError.mismatch
                    }
                }
                if case .withdrawn = result.outcome, case .withdrawal(let request) = operation {
                    omittedEnrollments.removeValue(forKey: request.enrollmentID)
                }
                try await updateOmissions(operation, result: result, omitted: &omitted, on: transaction)
                if insert, result.retiredArtifactID(in: operation) == nil {
                    try await receipt(entry.reservation, result, insert: true, on: sql)
                }
            }
            try await verifyProviderDisconnects(history, sealedCut: sealedCut, on: transaction)
        }
    }

    private func updateOmissions(
        _ operation: RecoveryRestriction,
        result: RecoveryJournalResult,
        omitted: inout [UUID: RecoveryOmittedPI],
        on transaction: any Database
    ) async throws {
        if case .studyGrant(let request) = operation, case .studyGrantRevoked(let effect) = result.outcome {
            omitted.removeValue(forKey: request.grantID)
            if let replacement = effect.replacement,
               let successor = try await omittedSuccessor(request, effect: effect, on: transaction) {
                guard omitted.updateValue(successor, forKey: replacement.grantID) == nil else { throw RecoveryGateError.mismatch }
            }
        }
        if case .restricted(let effect) = result.outcome {
            for grant in effect.grants {
                omitted.removeValue(forKey: grant.grantID)
            }
        }
    }

    private func applyRestriction(
        _ operation: RecoveryRestriction, result: RecoveryJournalResult, state: ReplayState, on transaction: any Database
    ) async throws -> RecoveryOmittedEnrollment? {
        switch (operation, result.outcome) {
        case let (.membership(request), .restricted(effect)):
            try await restrict(request, effect, state: state, latest: state.lastReceipted[request.membershipID] == result.sequence, on: transaction)
        case let (.withdrawal(request), .withdrawn(effect)):
            try await replayWithdrawal(request, effect, state: state, on: transaction)
        case let (.studyGrant(request), .studyGrantRevoked(effect)):
            try await replayStudyGrant(request, effect, apply: state.apply, omitted: state.omitted[request.grantID], on: transaction)
        case let (.invitationCode(request), .invitationCodeRetired(effect)):
            return try await replayInvitationCode(request, effect, apply: state.apply, on: transaction)
        case let (.delegation(request), .delegationRevoked(effect)):
            try await replayDelegation(request, effect, apply: state.apply, on: transaction)
        case let (.artifactDiscard(request), .artifactDiscarded(effect)):
            try await request.replay(effect, apply: state.apply, on: transaction)
        case let (.sourceRetirement(request), .sourceRetired(effect)):
            try await request.replay(effect, apply: state.apply, principal: principal, on: transaction)
        case let (.browserClose(request), .browserClosed):
            try await request.replay(result, apply: state.apply, recovery: self, on: transaction)
        case let (.providerDisconnect(link), .providerDisconnected(effect)):
            try await replayDisconnect(link, effect, apply: state.apply, on: transaction)
        default:
            try result.requireEmptyOutcome()
        }
        return nil
    }

    private func verify(sealedCut: UInt64, resultDigests: [Data]) async throws -> RecoveryJournal.History {
        let journal = try RecoveryJournal(store: store, reservationAuthority: gates, binding: gates.writer, epochStarts: epochStarts)
        let tip = UInt64(resultDigests.count)
        let history = try await journal.history(minimumTip: tip)
        guard sealedCut <= tip, history.tip == tip, history.sealedPrefix == tip else { throw RecoveryJournalError.incompleteHistory }
        var audits = Set<UUID>()
        var withdrawn = Set<UUID>()
        var revokedGrants = Set<UUID>()
        var successors = Set<UUID>()
        var codes = InvitationHistory()
        var revokedDelegations = Set<UUID>()
        var retiredArtifacts = Set<UUID>()
        var retiredSources = RecoverySourceRetirement.History()
        var disconnects = RecoveryProviderLink.History()
        var browser = RecoveryBrowserClose.History()
        for (entry, digest) in zip(history.entries, resultDigests) {
            guard let result = entry.result, try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result)) == digest else {
                throw RecoveryJournalError.conflictingBytes
            }
            try entry.reservation.operation.requireResultCapacity()
            try RecoveryArtifactDiscard.verifyResult(result, operation: entry.reservation.operation, retired: &retiredArtifacts, audits: &audits)
            try retiredSources.verify(result, operation: entry.reservation.operation, audits: &audits)
            try browser.verify(result, operation: entry.reservation.operation, audits: &audits)
            try disconnects.verify(result, operation: entry.reservation.operation, audits: &audits)
            if case .withdrawn(let effect) = result.outcome {
                guard case .withdrawal(let request) = entry.reservation.operation,
                      withdrawn.insert(request.enrollmentID).inserted, audits.insert(effect.auditID).inserted else {
                    throw RecoveryJournalError.invalidRecord
                }
            }
            if case .studyGrantRevoked(let effect) = result.outcome {
                guard case .studyGrant(let request) = entry.reservation.operation,
                      revokedGrants.insert(request.grantID).inserted, audits.insert(effect.auditID).inserted else {
                    throw RecoveryJournalError.invalidRecord
                }
                try Self.verifySuccessor(effect.replacement, revoked: revokedGrants, audits: &audits, successors: &successors)
            }
            try Self.verifyRetiredCode(entry.reservation.operation, outcome: result.outcome, history: &codes, withdrawn: withdrawn, audits: &audits)
            try Self.verifyDelegation(entry.reservation.operation, outcome: result.outcome, revoked: &revokedDelegations, audits: &audits)
            if case .restricted(let effect) = result.outcome {
                let team = try entry.reservation.operation.membership.teamID
                let scopes = Set(effect.grants.map { RecoveryScopeID.study(team: team, study: $0.studyID) }).union([.team(team)])
                let ids = [effect.auditID] + effect.invitations.map(\.auditID) + effect.grants.map(\.auditID)
                guard entry.reservation.scopes == RecoveryJournalScopes(read: [], write: Array(scopes)),
                      ids.allSatisfy({ audits.insert($0).inserted }),
                      effect.grants.allSatisfy({ revokedGrants.insert($0.grantID).inserted }) else { throw RecoveryJournalError.invalidRecord }
            }
        }
        try RecoveryArtifactDiscard.verifyEnrollmentLineage(in: history)
        return history
    }

    private func lockRestore(on sql: any SQLDatabase) async throws -> UInt64 {
        let writer = try await sql.raw("SELECT singleton FROM public.recovery_writer_attempts WHERE singleton FOR UPDATE NOWAIT").first()
        guard writer != nil,
              try await sql.raw("""
                  SELECT singleton FROM public.recovery_environment WHERE singleton AND NOT active
                      AND environment_id = \(bind: gates.writer.environmentID) AND generation = \(bind: gates.writer.datasetGeneration)
                      AND epoch = \(bind: gates.databaseEpoch) FOR UPDATE
                  """)
                  .all().count == 1 else { throw RecoveryGateError.inactive }
        let pending = try await sql.raw("SELECT 1 FROM public.recovery_pending LIMIT 1").first()
        guard pending == nil,
              try await sql.raw("SELECT 1 FROM public.recovery_browser_transfers WHERE delivery_id IS NOT NULL LIMIT 1").all().isEmpty,
              let count = try await sql.raw("""
                  SELECT count(*) AS total FROM public.recovery_operations
                  HAVING count(*) = (SELECT count(*) FROM public.recovery_reservation_winners)
                     AND count(*) FILTER (WHERE NOT sealed OR attempt_id IS NOT NULL OR cleanup_dispatch_id IS NOT NULL) = 0
                  """)
                  .first(decodingColumn: "total", as: Int64.self) else { throw RecoveryGateError.pending }
        return UInt64(count)
    }
}


extension RecoveryMembershipReplay {
    /// Rebuild the original sealed binding only with the effect and its recovery audit, in the same transaction.
    private func receipt(
        _ reservation: RecoveryJournalReservation, _ result: RecoveryJournalResult, insert: Bool, on sql: any SQLDatabase
    ) async throws {
        let operation = try RecoveryGateOperation(reservation)
        let binding = reservation.binding
        guard let epoch = Int64(exactly: binding.writerEpoch) else { throw RecoveryGateError.invalid }
        let slot = Int64(reservation.sequence)
        let digest = result.reservationDigest
        let bytes = try RecoveryJournalEncoding.encode(result)
        let retired = result.retiredArtifactID(in: reservation.operation)
        if insert {
            try await sql.raw("""
                INSERT INTO public.recovery_reservation_winners (environment_id, generation, sequence, digest)
                VALUES (\(bind: binding.environmentID), \(bind: binding.datasetGeneration), \(bind: slot), \(bind: digest))
                """)
                .run()
            try await sql.raw("""
                INSERT INTO public.recovery_operations (operation_id, environment_id, generation, epoch, request, scopes,
                    candidate, reservation, winner, outbox, sealed, retired_artifact_id)
                VALUES (\(bind: operation.id), \(bind: binding.environmentID), \(bind: binding.datasetGeneration), \(bind: epoch),
                    \(bind: operation.requestBytes), \(bind: operation.scopes.json)::text::jsonb, \(bind: slot),
                    \(bind: digest), \(bind: digest), \(bind: bytes), true, \(bind: retired))
                """)
                .run()
        }
        guard try await sql.raw("""
            SELECT 1 FROM public.recovery_operations o JOIN public.recovery_reservation_winners w USING (environment_id, generation)
            WHERE o.candidate = w.sequence AND o.winner = w.digest AND operation_id = \(bind: operation.id)
                AND environment_id = \(bind: binding.environmentID) AND generation = \(bind: binding.datasetGeneration)
                AND epoch = \(bind: epoch) AND candidate = \(bind: slot) AND request = \(bind: operation.requestBytes)
                AND scopes = \(bind: operation.scopes.json)::text::jsonb AND reservation = \(bind: digest)
                AND winner = reservation AND outbox = \(bind: bytes) AND sealed AND attempt_id IS NULL AND cleanup_dispatch_id IS NULL
                AND retired_artifact_id IS NOT DISTINCT FROM \(bind: retired)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}


extension RecoveryMembershipReplay {
    private func verifyReceiptedPrefix(
        _ history: RecoveryJournal.History,
        prefix: UInt64,
        sealedCut: UInt64,
        on transaction: any Database,
        sql: any SQLDatabase
    ) async throws -> [UUID: UInt64] {
        var lastReceipted: [UUID: UInt64] = [:]
        for entry in history.entries.prefix(Int(prefix)) {
            try Task.checkCancellation()
            guard let result = entry.result else { throw RecoveryGateError.pending }
            if result.sequence > sealedCut, case .restricted = result.outcome {
                let id = try entry.reservation.operation.membership.membershipID
                lastReceipted[id] = result.sequence
            }
            try await receipt(entry.reservation, result, insert: false, on: sql)
            guard result.sequence <= sealedCut else { continue }
            try await verifyBrowserReceipt(entry.reservation.operation, result: result, on: transaction)
            if case .delegationRevoked(let effect) = result.outcome {
                guard case .delegation(let request) = entry.reservation.operation else { throw RecoveryGateError.invalid }
                try await replayDelegation(request, effect, apply: false, on: transaction, checkpoint: true)
            }
            if case .artifactDiscarded(let effect) = result.outcome {
                guard case .artifactDiscard(let request) = entry.reservation.operation else { throw RecoveryGateError.invalid }
                try await request.replay(effect, apply: false, on: transaction)
            }
            if case .sourceRetired(let effect) = result.outcome {
                guard case .sourceRetirement(let request) = entry.reservation.operation else { throw RecoveryGateError.invalid }
                try await request.replay(effect, apply: false, principal: principal, on: transaction, checkpoint: true)
            }
        }
        return lastReceipted
    }

    private func replayWithdrawal(
        _ request: RecoveryWithdrawal, _ effect: RecoveryWithdrawalEffect, state: ReplayState, on transaction: any Database
    ) async throws {
        if let omitted = state.omittedEnrollments[request.enrollmentID] {
            try await withdrawOmitted(request, effect, omitted: omitted, apply: state.apply, on: transaction)
        } else {
            guard try await Enrollment.find(request.enrollmentID, on: transaction) != nil else { throw RecoveryGateError.missingTarget }
            try await withdraw(request, effect, apply: state.apply, on: transaction)
        }
    }

    private func restrict(
        _ request: RecoveryMembershipOperation, _ effect: RecoveryMembershipEffect, state: ReplayState, latest: Bool, on transaction: any Database
    ) async throws {
        let apply = state.apply
        let team = request.teamID
        let id = request.membershipID
        guard let sql = transaction as? any SQLDatabase, try await TeamRows.lock(team, on: transaction) != nil,
              let member = try await TeamMembershipRepository.find(id, in: team, on: transaction),
              try await principal(member.member, transaction) == request.principalID else { throw RecoveryGateError.missingTarget }
        let removing = effect.state == .removed
        guard !apply || (member.removedAt == nil && member.role.rawValue == request.predecessorRole.rawValue
            && UInt64(exactly: member.version) == request.predecessorVersion) else { throw RecoveryGateError.mismatch }
        for invitation in effect.invitations {
            try await revoke(invitation, member: member, recipient: removing, apply: apply, on: sql)
        }
        let remaining = try await TeamMembershipRepository.restrictionInvitations(
            of: member.member, in: team, includeRecipient: removing, on: transaction
        )
        guard remaining.isEmpty, try await TeamMembershipRepository.lock(id, in: team, on: transaction) != nil else {
            throw RecoveryGateError.mismatch
        }
        if removing {
            try await revokeGrants(effect.grants, member: member, request: request, state: state, on: transaction)
        }
        if apply {
            try await update(member, effect, on: sql)
        }
        if apply || latest || removing {
            try await verifyMembership(request, effect, on: sql)
        }
        let event = AuditEvent(
            context: .init(actor: Self.actor, correlationID: effect.auditID),
            action: removing ? .teamMemberRemoved : .teamMemberRoleChanged,
            scope: .group(groupID: team),
            target: .init(id: id, version: removing ? nil : "researcher")
        )
        try await audit(event, apply: apply, on: sql)
    }

    private func verifyMembership(
        _ request: RecoveryMembershipOperation, _ effect: RecoveryMembershipEffect, on sql: any SQLDatabase
    ) async throws {
        guard let version = Int64(exactly: effect.resultingVersion) else { throw RecoveryGateError.mismatch }
        let time = timestamp(effect.effectiveAtMicroseconds)
        let state: SQLQueryString = effect.state == .removed
            ? """
              role = \(bind: request.predecessorRole.rawValue) AND removed_at = \(time)
                  AND removed_by_issuer = \(bind: Self.actor.issuer) AND removed_by_subject = \(bind: Self.actor.subject)
              """
            : "role = 'researcher' AND updated_at = \(time) AND removed_at IS NULL AND removed_by_issuer IS NULL AND removed_by_subject IS NULL"
        guard try await sql.raw("""
            SELECT id FROM public.team_memberships
            WHERE id = \(bind: request.membershipID) AND group_id = \(bind: request.teamID) AND version = \(bind: version) AND \(state)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    private func revokeGrants(
        _ grants: [RecoveryMembershipEffect.GrantRevocation],
        member: TeamMemberRecord,
        request: RecoveryMembershipOperation,
        state: ReplayState,
        on transaction: any Database
    ) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        let active = try await TeamMembershipRepository.lockActive(of: member.member, in: member.groupID, on: transaction)
        guard active == nil || active?.id == member.id else { throw RecoveryGateError.mismatch }
        let cascade = Set(grants.map(\.grantID))
        guard state.omitted.allSatisfy({ $0.value.membershipID != member.id || cascade.contains($0.key) }) else {
            throw RecoveryGateError.mismatch
        }
        for grant in grants {
            try await revoke(grant, request: request, state: state, on: sql)
        }
        guard try await StudyAccessRepository.active(membership: member.id, on: transaction, limit: 1).isEmpty else {
            throw RecoveryGateError.mismatch
        }
    }

    // Ordinary repositories use the current clock. Replay must retain the original cutoff to the microsecond.
    func timestamp(_ micros: Int64) -> SQLQueryString {
        """
        (TIMESTAMPTZ 'epoch' + \(bind: micros / 1_000_000)::bigint * INTERVAL '1 second'
            + \(bind: micros % 1_000_000)::bigint * INTERVAL '1 microsecond')
        """
    }

    private func update(_ member: TeamMemberRecord, _ effect: RecoveryMembershipEffect, on sql: any SQLDatabase) async throws {
        let time = timestamp(effect.effectiveAtMicroseconds)
        let change: SQLQueryString = effect.state == .removed
            ? "removed_at = \(time), removed_by_issuer = \(bind: Self.actor.issuer), removed_by_subject = \(bind: Self.actor.subject)"
            : "role = 'researcher', updated_at = \(time)"
        guard try await sql.raw("""
            UPDATE public.team_memberships SET version = version + 1, \(change)
            WHERE id = \(bind: member.id) AND group_id = \(bind: member.groupID) AND version = \(bind: member.version)
                AND role = \(bind: member.role.rawValue) AND removed_at IS NULL AND updated_at <= \(time)
            RETURNING id
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    private func revoke(
        _ invitation: RecoveryMembershipEffect.InvitationRevocation, member: TeamMemberRecord, recipient: Bool, apply: Bool, on sql: any SQLDatabase
    ) async throws {
        let time = timestamp(invitation.effectiveAtMicroseconds)
        let id = invitation.invitationID
        let target: SQLQueryString = """
            i.id = \(bind: id) AND i.group_id = \(bind: member.groupID) AND i.accepted_at IS NULL
                AND ((i.created_by_issuer = \(bind: member.member.issuer) AND i.created_by_subject = \(bind: member.member.subject))
                    OR (\(bind: recipient) AND EXISTS (
                        SELECT FROM public.researcher_identities p WHERE p.identity_kind = i.identity_kind AND p.identity = i.identity
                            AND p.issuer = \(bind: member.member.issuer) AND p.subject = \(bind: member.member.subject)
                    )))
            """
        if apply {
            guard try await sql.raw("""
                UPDATE public.team_invitations i SET revoked_at = \(time),
                    revoked_by_issuer = \(bind: Self.actor.issuer), revoked_by_subject = \(bind: Self.actor.subject)
                WHERE \(target) AND i.revoked_at IS NULL RETURNING id
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        }
        guard try await sql.raw("""
            SELECT id FROM public.team_invitations i WHERE \(target)
                AND revoked_at = \(time) AND revoked_by_issuer = \(bind: Self.actor.issuer) AND revoked_by_subject = \(bind: Self.actor.subject)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
        let event = AuditEvent(
            context: .init(actor: Self.actor, correlationID: invitation.auditID),
            action: .teamInvitationRevoked,
            scope: .group(groupID: member.groupID),
            target: .init(id: id)
        )
        try await audit(event, apply: apply, on: sql)
    }

    private func revoke(
        _ grant: RecoveryMembershipEffect.GrantRevocation, request: RecoveryMembershipOperation, state: ReplayState, on sql: any SQLDatabase
    ) async throws {
        let time = timestamp(grant.effectiveAtMicroseconds)
        let target: SQLQueryString = """
            id = \(bind: grant.grantID) AND group_id = \(bind: request.teamID) AND membership_id = \(bind: request.membershipID)
                AND study_id = \(bind: grant.studyID) AND kind = \(bind: grant.kind.rawValue)
            """
        if try await RecoveryOmittedPI.absent(grant.grantID, on: sql) {
            guard state.omitted[grant.grantID]?.matches(grant, member: request) == true else { throw RecoveryGateError.mismatch }
        } else {
            guard state.omitted[grant.grantID] == nil else { throw RecoveryGateError.mismatch }
            if state.apply {
                guard try await sql.raw("""
                    UPDATE public.study_grants SET revoked_at = \(time),
                        revoked_by_issuer = \(bind: Self.actor.issuer), revoked_by_subject = \(bind: Self.actor.subject)
                    WHERE \(target) AND revoked_at IS NULL RETURNING id
                    """)
                    .all().count == 1 else { throw RecoveryGateError.mismatch }
            }
            guard try await sql.raw("""
                SELECT id FROM public.study_grants WHERE \(target) AND revoked_at = \(time)
                    AND revoked_by_issuer = \(bind: Self.actor.issuer) AND revoked_by_subject = \(bind: Self.actor.subject)
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        }
        let event = AuditEvent(
            context: .init(actor: Self.actor, correlationID: grant.auditID),
            action: .studyAccessRevoked,
            scope: .study(studyID: grant.studyID, groupID: request.teamID),
            target: .init(id: grant.grantID, version: grant.kind.rawValue)
        )
        try await audit(event, apply: state.apply, on: sql)
    }
}
