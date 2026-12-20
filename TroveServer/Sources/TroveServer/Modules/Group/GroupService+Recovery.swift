// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation


extension GroupService {
    private struct MembershipRequest: Sendable {
        let action: RecoveryMembershipOperation.Action
        let membershipID: UUID
        let operationID: UUID
        let expectedVersion: Int64?
    }

    private enum MembershipPreparation: Sendable {
        case unchanged(TeamMemberRecord)
        case registered(RecoveryGateRecord)
    }

    static let recoveryUnavailable = ServerError(
        status: .serviceUnavailable, title: "Recovery Unavailable", detail: "Try again later"
    )

    /// Ordinary effects require only the SQL gate. Establish read-committed isolation before either the gate or
    /// the existing authorization/team locks. In inactive mode the original transaction remains authoritative.
    func groupEffect<Value: Sendable>(
        _ team: UUID,
        study: UUID? = nil,
        writingStudy: Bool = false,
        perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        if let study {
            let key = RecoveryScopeID.study(team: team, study: study)
            return try await groupEffect(
                read: writingStudy ? [.team(team)] : [key], write: writingStudy ? [key] : [], perform: perform
            )
        }
        return try await groupEffect(read: [.team(team)], perform: perform)
    }

    func groupEffect<Value: Sendable>(
        read: Set<RecoveryScopeID>,
        write: Set<RecoveryScopeID> = [],
        perform: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        if case .active(let runtime) = recovery, !read.isEmpty || !write.isEmpty {
            do {
                return try await runtime.gates.effect(RecoveryGateScopes(read: read, write: write), perform: perform)
            } catch is RecoveryGateError {
                throw Self.recoveryUnavailable
            }
        }
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            return try await perform(transaction)
        }
    }

    /// Construct the canonical request under the existing team lock. It contains only immutable row identifiers,
    /// an independently resolved opaque principal and the exact membership version and cascade closure.
    private func restrictionPlan(
        _ input: MembershipRequest, access: TeamAdministrationAccess, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> (member: TeamMemberRecord, operation: RecoveryGateOperation?) {
        let action = input.action
        let membershipID = input.membershipID
        let administration = try await authorizationService.authorizeTeamAdministration(access, on: transaction, isolationEstablished: true)
        let team = access.groupID
        guard let member = try await TeamMembershipRepository.find(membershipID, in: team, on: transaction) else {
            throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
        }
        if action == .demoteAdministrator {
            guard member.removedAt == nil else { throw ServerError.conflict("The membership was removed") }
            try Self.requireRoleChangeAuthority(member, administration: administration)
            guard member.version == input.expectedVersion else { throw ServerError.preconditionFailed("The membership changed") }
            if member.role == .researcher {
                return (member, nil)
            }
        } else if member.removedAt != nil {
            return (member, nil)
        }
        if member.role == .admin {
            try await Self.requireAnotherAdministrator(besides: member, on: transaction)
        }
        guard let version = UInt64(exactly: member.version),
              let role = RecoveryMembershipOperation.Role(rawValue: member.role.rawValue) else {
            throw RecoveryGateError.invalid
        }
        let invitations = try await TeamMembershipRepository.restrictionInvitations(
            of: member.member, in: team, includeRecipient: action == .remove, on: transaction
        )
        let remaining = RecoveryMembershipOperation.maximumRevocations - invitations.count
        guard remaining >= 0 else { throw RecoveryJournalError.invalidRecord }
        let grants = action == .remove
            ? try await StudyAccessRepository.active(membership: member.id, on: transaction, limit: remaining + 1)
            : []
        guard grants.count <= remaining, grants.allSatisfy({ $0.groupID == team && $0.membershipID == member.id }) else {
            throw RecoveryGateError.mismatch
        }
        let request = RecoveryMembershipOperation(
            action: action,
            teamID: team,
            membershipID: member.id,
            principalID: try await runtime.principal(member.member, transaction),
            predecessorRole: role,
            predecessorVersion: version,
            invitationIDs: invitations,
            grantIDs: grants.map(\.id)
        )
        let write = Set(grants.map { RecoveryScopeID.study(team: team, study: $0.studyID) }).union([.team(team)])
        return (member, try .init(id: input.operationID, request: request, scopes: RecoveryGateScopes(write: write)))
    }

    func restrictMembership(
        _ action: RecoveryMembershipOperation.Action,
        membershipID: UUID,
        expectedVersion: Int64?,
        access: TeamAdministrationAccess,
        runtime: RecoveryMembershipRuntime
    ) async throws -> TeamMemberRecord {
        do {
            let request = MembershipRequest(action: action, membershipID: membershipID, operationID: UUID(), expectedVersion: expectedVersion)
            return try await journalMembership(request, access: access, runtime: runtime)
        } catch is RecoveryGateError {
            throw Self.recoveryUnavailable
        } catch is RecoveryJournalError {
            throw Self.recoveryUnavailable
        }
    }

    private func prepareMembership(
        _ request: MembershipRequest, access: TeamAdministrationAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> MembershipPreparation {
        let gates = runtime.gates
        let action = request.action
        let membershipID = request.membershipID
        if let pending = try await gates.pendingMembership(in: access.groupID), !pending.sealed {
            // A retry may reconcile only its own operation binding, and the caller must still administer this team.
            guard case .membership(let bound) = pending.operation.request, bound.membershipID == membershipID, bound.action == action else {
                throw RecoveryGateError.pending
            }
            try await gates.transaction { transaction, _ in
                let administration = try await self.authorizationService.authorizeTeamAdministration(
                    access, on: transaction, isolationEstablished: true
                )
                if action == .demoteAdministrator {
                    guard request.expectedVersion == Int64(exactly: bound.predecessorVersion) else {
                        throw ServerError.preconditionFailed("The membership changed")
                    }
                    guard let member = try await TeamMembershipRepository.find(membershipID, in: access.groupID, on: transaction) else {
                        throw RecoveryGateError.missingTarget
                    }
                    try Self.requireRoleChangeAuthority(member, administration: administration)
                }
            }
            return .registered(pending)
        }

        let plan = try await gates.effect(RecoveryGateScopes(write: [.team(access.groupID)])) { transaction in
            try await self.restrictionPlan(request, access: access, runtime: runtime, on: transaction)
        }
        // An already completed request returns only through the ordinary SQL gate above.
        guard let operation = plan.operation else {
            return .unchanged(plan.member)
        }
        let record = try await gates.register(operation) { transaction in
            let current = try await self.restrictionPlan(request, access: access, runtime: runtime, on: transaction)
            guard current.operation == operation else { throw RecoveryGateError.mismatch }
        }
        return .registered(record)
    }

    private func journalMembership(
        _ request: MembershipRequest, access: TeamAdministrationAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> TeamMemberRecord {
        let gates = runtime.gates
        let record: RecoveryGateRecord
        switch try await prepareMembership(request, access: access, runtime: runtime) {
        case .unchanged(let member):
            return member
        case .registered(let registered):
            record = registered
        }
        let reservation: RecoveryJournalReservation
        let result: RecoveryJournalResult
        let captured: TeamMemberRecord?
        if let committed = record.outbox, let existing = record.reservation {
            reservation = existing
            result = committed
            captured = nil
        } else {
            reservation = try await runtime.reserve(record)
            do {
                (result, captured) = try await decideMembership(reservation, access: access, runtime: runtime)
            } catch RecoveryGateError.missingTarget {
                // A deleted dependency rejects the reservation only when SQL independently confirms its absence.
                let rejected = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await gates.rejectMissing(reservation, result: rejected)
                result = rejected
                captured = nil
            }
        }
        // The result binds the version that actually committed. Return that incarnation only after exact journal
        // readback, even when the original response failed after SQL commit.
        guard case .restricted = result.outcome else {
            try await runtime.seal(result, reservation: reservation)
            throw ServerError.conflict("The membership restriction could not be applied")
        }
        if let captured {
            try await runtime.seal(result, reservation: reservation)
            return captured
        }
        return try await retryResponse(request, access: access, runtime: runtime, reservation: reservation, result: result)
    }

    private func retryResponse(
        _ request: MembershipRequest,
        access: TeamAdministrationAccess,
        runtime: RecoveryMembershipRuntime,
        reservation: RecoveryJournalReservation,
        result: RecoveryJournalResult
    ) async throws -> TeamMemberRecord {
        guard case .restricted(let effect) = result.outcome else { throw RecoveryGateError.mismatch }
        let response: TeamMemberRecord? = try await runtime.seal(result, reservation: reservation) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(
                access, on: transaction, isolationEstablished: true
            )
            guard let member = try await TeamMembershipRepository.find(request.membershipID, in: access.groupID, on: transaction),
                  UInt64(exactly: member.version) == effect.resultingVersion else { throw RecoveryGateError.mismatch }
            if request.action == .demoteAdministrator {
                try Self.requireRoleChangeAuthority(member, administration: administration)
                guard member.removedAt == nil, member.role == .researcher else { throw RecoveryGateError.mismatch }
            } else {
                guard member.removedAt != nil else { throw RecoveryGateError.mismatch }
            }
            return member
        }
        guard let response else { throw RecoveryGateError.mismatch }
        return response
    }

    private func decideMembership(
        _ reservation: RecoveryJournalReservation, access: TeamAdministrationAccess, runtime: RecoveryMembershipRuntime
    ) async throws -> (RecoveryJournalResult, TeamMemberRecord?) {
        let operation = try RecoveryGateOperation(reservation)
        let bound = try operation.request.membership
        let action = bound.action
        let membershipID = bound.membershipID
        guard let version = Int64(exactly: bound.predecessorVersion) else { throw RecoveryGateError.invalid }
        let request = MembershipRequest(action: action, membershipID: membershipID, operationID: operation.id, expectedVersion: version)
        return try await runtime.gates.decideMembership(reservation) { transaction in
            do {
                let plan = try await self.restrictionPlan(request, access: access, runtime: runtime, on: transaction)
                guard plan.operation == operation else {
                    return (.rejected, nil)
                }
                let administration = try await self.authorizationService.authorizeTeamAdministration(
                    access, on: transaction, isolationEstablished: true
                )
                let mutation = switch action {
                case .remove:
                    try await Self.remove(membershipID, administration: administration, on: transaction)
                case .demoteAdministrator:
                    try await Self.changeRole(
                        .researcher, membershipID: membershipID, expectedVersion: version, administration: administration, on: transaction
                    )
                }
                let outcome = try mutation.restriction(action)
                guard case .restricted(let effect) = outcome,
                      effect.invitations.map(\.invitationID) == bound.invitationIDs,
                      effect.grants.map(\.grantID) == bound.grantIDs,
                      effect.grants.allSatisfy({ operation.scopes.write.contains(.study(team: access.groupID, study: $0.studyID)) }) else {
                    // Expiration or another closure change invalidated this exact request. The gate rolls back
                    // the callback's writes and records an empty rejected result.
                    return (.rejected, nil)
                }
                return (outcome, mutation.member)
            } catch is ServerError {
                // Authorization and domain preconditions may change while the reservation is being written.
                // The gate's savepoint proves rollback before recording the rejection.
                return (.rejected, nil)
            }
        }
    }
}
