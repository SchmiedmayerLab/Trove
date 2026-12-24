//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPITypes


/// Complete enrollment discovery at a lifecycle boundary, separate from bounded offline acquisition.
/// A failed refresh preserves accepted plans; known withdrawals are retained even if another request fails.
public enum ParticipantCollectionRefresh {
    /// Session shared by collection-plan updates and delivery commits.
    public typealias SessionFence = JournalSessionFence

    public enum RefreshError: Error, Equatable {
        case authenticationRequired
        case unavailable
    }

    /// Fetch all active plans with the captured session, then atomically replace the retained observation.
    public static func refresh(
        journal: EventDeliveryJournal,
        scope: DeliveryScope,
        client: any APIProtocol,
        fence: SessionFence,
        validateSession: @Sendable () async throws -> Void
    ) async throws -> ParticipantCollectionState {
        guard journal.scope == scope else { throw DeliveryJournalError.wrongScope }
        try await checkSession(validateSession)
        var expected = try await journal.collectionState()
        let enrollments = try await enrollments(client)
        try await checkSession(validateSession)
        let identifiers = try enrollmentIDs(enrollments)
        // A study that closed data collection stops collection like a withdrawal; its queued records are still sent.
        let stopped = Set(zip(enrollments, identifiers).filter { !collects($0.0) }.map(\.1))
        expected = try await fence.stop(stopped, in: journal, replacing: expected, confirmedTerminal: true)
        let withdrawn = Set(zip(enrollments, identifiers).filter { $0.0.withdrawnAt != nil }.map(\.1))
        try await fence.confirmWithdrawals(of: withdrawn, in: journal, state: expected)
        var plans: [Components.Schemas.ParticipantCollectionPlan] = []
        for (enrollment, id) in zip(enrollments, identifiers) where collects(enrollment) {
            try await checkSession(validateSession)
            let plan = try await plan(id, client: client)
            try await checkSession(validateSession)
            _ = try ParticipantCollectionSnapshot(plans: [plan], enrollmentIDs: [id])
            guard UUID(uuidString: plan.studyId) == UUID(uuidString: enrollment.studyId) else {
                throw DeliveryJournalError.staleCollectionState
            }
            if plan.studyExecution == .closed {
                guard plan.windows.isEmpty else { throw DeliveryJournalError.staleCollectionState }
                expected = try await fence.stop([id], in: journal, replacing: expected, confirmedTerminal: true)
                continue
            }
            guard plan.stateVersion >= enrollment.stateVersion, plan.endsAt == enrollment.endsAt else {
                throw DeliveryJournalError.staleCollectionState
            }
            if let previous = expected.collections.first(where: { UUID(uuidString: $0.id) == id })?.plan,
               !previous.windows.isEmpty, plan.windows.isEmpty {
                guard plan.stateVersion > previous.stateVersion, plan.asOf >= previous.asOf else {
                    throw DeliveryJournalError.staleCollectionState
                }
                expected = try await fence.stop([id], in: journal, replacing: expected)
                // The accepted windows name the queued records to remove once the enrollment shows its withdrawal.
                plans.append(previous)
                continue
            }
            plans.append(plan)
        }
        let activeIDs = try plans.map { plan in
            guard let id = UUID(uuidString: plan.enrollmentId) else { throw DeliveryJournalError.staleCollectionState }
            return id
        }
        let snapshot = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: activeIDs)
        try await checkSession(validateSession)
        let retained = try await fence.retain(snapshot, in: journal, replacing: expected)
        try await checkSession(validateSession)
        return retained
    }

    private static func collects(_ enrollment: Components.Schemas.EnrollmentResponse) -> Bool {
        enrollment.withdrawnAt == nil && enrollment.studyExecution != .closed
    }

    private static func enrollmentIDs(_ enrollments: [Components.Schemas.EnrollmentResponse]) throws -> [UUID] {
        guard enrollments.count <= 128 else { throw ParticipantCollectionSnapshot.CollectionError.invalidPlan }
        let ids = try enrollments.map { enrollment in
            guard let id = UUID(uuidString: enrollment.id), enrollment.stateVersion > 0 else {
                throw ParticipantCollectionSnapshot.CollectionError.invalidPlan
            }
            return id
        }
        guard Set(ids).count == ids.count else { throw ParticipantCollectionSnapshot.CollectionError.invalidPlan }
        return ids
    }

    private static func enrollments(_ client: any APIProtocol) async throws -> [Components.Schemas.EnrollmentResponse] {
        do {
            switch try await client.getParticipantEnrollments(.init()) {
            case .ok(let response): return try response.body.json
            case .unauthorized: throw RefreshError.authenticationRequired
            default: throw RefreshError.unavailable
            }
        } catch {
            try Task.checkCancellation()
            throw error as? RefreshError ?? .unavailable
        }
    }

    private static func plan(_ id: UUID, client: any APIProtocol) async throws -> Components.Schemas.ParticipantCollectionPlan {
        do {
            switch try await client.getParticipantCollectionPlan(.init(path: .init(enrollmentId: id.uuidString.lowercased()))) {
            case .ok(let response): return try response.body.json
            case .unauthorized: throw RefreshError.authenticationRequired
            default: throw RefreshError.unavailable
            }
        } catch {
            try Task.checkCancellation()
            throw error as? RefreshError ?? .unavailable
        }
    }

    private static func checkSession(_ validate: @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        do {
            try await validate()
        } catch {
            try Task.checkCancellation()
            throw RefreshError.authenticationRequired
        }
        try Task.checkCancellation()
    }
}


extension JournalSessionFence {
    /// Record a local stop for the captured session, independently of plan revisions.
    public func stopCollection(for enrollmentID: UUID, in journal: isolated EventDeliveryJournal) throws {
        _ = try whileActive(or: ParticipantCollectionRefresh.RefreshError.authenticationRequired) {
            try journal.stopCollection(for: enrollmentID)
        }
    }

    fileprivate func stop(
        _ ids: Set<UUID>,
        in journal: isolated EventDeliveryJournal,
        replacing expected: ParticipantCollectionState,
        confirmedTerminal: Bool = false
    ) throws -> ParticipantCollectionState {
        try whileActive(or: ParticipantCollectionRefresh.RefreshError.authenticationRequired) {
            try journal.stopCollection(for: ids, replacing: expected, confirmedTerminal: confirmedTerminal)
        }
    }

    fileprivate func confirmWithdrawals(
        of enrollments: Set<UUID>, in journal: isolated EventDeliveryJournal, state: ParticipantCollectionState
    ) throws {
        try whileActive(or: ParticipantCollectionRefresh.RefreshError.authenticationRequired) {
            try journal.confirmWithdrawals(of: enrollments, state: state)
        }
    }

    fileprivate func retain(
        _ snapshot: ParticipantCollectionSnapshot, in journal: isolated EventDeliveryJournal, replacing expected: ParticipantCollectionState
    ) throws -> ParticipantCollectionState {
        try whileActive(or: ParticipantCollectionRefresh.RefreshError.authenticationRequired) {
            try journal.retainCollectionSnapshot(snapshot, replacing: expected)
        }
    }
}
