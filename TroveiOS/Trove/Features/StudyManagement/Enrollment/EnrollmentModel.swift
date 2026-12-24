//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Grove
import SwiftUI
import TroveAPIClient


enum EnrollmentModelError: LocalizedError {
    case enrollmentStateUnavailable
    case mutationInProgress

    var errorDescription: String? {
        switch self {
        case .enrollmentStateUnavailable:
            String(
                localized: "Enrollment status must be loaded before it can be changed.",
                comment: "Error shown when an enrollment change is attempted before its current status is available."
            )
        case .mutationInProgress:
            String(
                localized: "Another enrollment change is already in progress.",
                comment: "Error shown when an enrollment change is attempted while another change is still running."
            )
        }
    }
}


@MainActor
@Observable
final class EnrollmentModel: Module, EnvironmentAccessible {
    /// A bounded transport seam; production requests use a client bound to the captured session.
    struct Transport {
        var session: @MainActor () -> KeycloakSessionSnapshot?
        var list: @MainActor (KeycloakSessionSnapshot) async throws -> [Trove.Enrollment]
        var enroll: @MainActor (KeycloakSessionSnapshot, String, String?) async throws -> Trove.Enrollment
        var stopCollection: @MainActor (KeycloakSessionSnapshot, String) async throws -> Void
        var stoppedEnrollments: @MainActor (KeycloakSessionSnapshot) async throws -> Set<String>
        var withdraw: @MainActor (KeycloakSessionSnapshot, String) async throws -> Trove.Enrollment
    }

    private struct PendingStop {
        let id: UUID
        let enrollmentID: String
        let task: Task<Void, any Error>
    }

    @ObservationIgnored @Dependency(TroveAPIModule.self) private var api
    @ObservationIgnored @Dependency(HealthDataModel.self) private var healthData
    @ObservationIgnored private let transport: Transport?
    @ObservationIgnored private var pendingStop: PendingStop?
    @ObservationIgnored private var sentWithdrawals: [String: Task<Trove.Enrollment, any Error>] = [:]

    private var storedState: LoadingState<[Trove.Enrollment]> = .idle
    private var storedCollectionStops: Set<String> = []
    private var storedSession: KeycloakSessionSnapshot?
    private var refreshID: UUID?
    private var mutationID: UUID?

    var state: LoadingState<[Trove.Enrollment]> {
        currentSession != nil && currentSession == storedSession ? storedState : .idle
    }

    var isMutating: Bool {
        currentSession != nil && currentSession == storedSession && mutationID != nil
    }

    private var currentSession: KeycloakSessionSnapshot? {
        if let transport {
            return transport.session()
        }
        return api.sessionSnapshot
    }

    init(transport: Transport? = nil) {
        self.transport = transport
    }

    /// Also checked on every read, so delayed view callbacks cannot expose the prior account's state.
    func invalidateSession() {
        storedState = .idle
        storedSession = nil
        storedCollectionStops = []
        pendingStop?.task.cancel()
        pendingStop = nil
        sentWithdrawals.values.forEach { $0.cancel() }
        sentWithdrawals = [:]
        refreshID = nil
        mutationID = nil
    }

    func refresh() async {
        guard let session = synchronizeSession(), mutationID == nil else {
            return
        }
        let identifier = UUID()
        refreshID = identifier
        let hadValue = storedState.value != nil
        storedState.beginLoading()
        defer {
            if refreshID == identifier { refreshID = nil }
        }
        do {
            // Read before the listing, so a stop recorded meanwhile for a closed or withdrawn enrollment is never
            // taken for the participant's own withdrawal.
            let stopped = try await stoppedEnrollments(for: session)
            guard isCurrent(session), refreshID == identifier else {
                return
            }
            storedCollectionStops.formUnion(stopped)
            let enrollments: [Trove.Enrollment]
            if let transport {
                enrollments = try await transport.list(session)
            } else {
                enrollments = try await api.requireClient(for: session).getParticipantEnrollments(.init()).ok.body.json
            }
            // Terminal closure persists independently of presentation ordering. Background acquisition
            // may still be using the saved plan while a newer enrollment request is in progress.
            try await stopConfirmedClosures(enrollments, for: session)
            guard isCurrent(session), refreshID == identifier else {
                return
            }
            guard !Task.isCancelled else {
                storedState.cancelLoading()
                return
            }
            resolveEnrollments(enrollments)
            await resendWithdrawals(stopped, for: session)
        } catch {
            guard isCurrent(session), refreshID == identifier else {
                return
            }
            if Task.isCancelled {
                storedState.cancelLoading()
            } else {
                storedState.reject(with: error)
                if hadValue {
                    ErrorHandler.shared.handle(error)
                }
            }
        }
    }

    func enroll(studyId: String, invitationCode: String? = nil) async throws {
        try await mutate { session in
            if let transport = self.transport {
                return try await transport.enroll(session, studyId, invitationCode)
            }
            return try await self.api.requireClient(for: session).postParticipantStudiesStudyIdEnrollments(
                .init(path: .init(studyId: studyId), body: .json(.init(invitationCode: invitationCode)))
            ).created.body.json
        }
    }

    func withdraw(enrollmentId: String) async throws {
        try await withdraw(enrollmentId: enrollmentId, reloadServerState: false)
    }

    /// Saved settings permit a restrictive local stop even when profile/enrollment discovery is offline.
    /// Capture the presenting session so an old confirmation cannot affect a replacement account.
    func withdrawSavedCollection(enrollmentId: String, for captured: KeycloakSessionSnapshot) async throws {
        guard currentSession == captured else { throw CancellationError() }
        try await withdraw(enrollmentId: enrollmentId, reloadServerState: true)
    }

    func isCollectionStopped(enrollmentId: String) -> Bool {
        currentSession != nil && currentSession == storedSession && storedCollectionStops.contains(enrollmentId.lowercased())
    }

    private func withdraw(enrollmentId: String, reloadServerState: Bool) async throws {
        try await mutate(requiresLoadedState: !reloadServerState) { session in
            try await self.stopCollection(enrollmentId: enrollmentId, for: session)
            if reloadServerState, let completed = try await self.confirmExistingWithdrawal(enrollmentId: enrollmentId, for: session) {
                return completed
            }
            try Task.checkCancellation()
            return try await self.sendWithdrawal(enrollmentId: enrollmentId, for: session)
        }
    }

    /// A lost withdrawal response must not trap retries in an "already withdrawn" conflict.
    private func confirmExistingWithdrawal(enrollmentId: String, for session: KeycloakSessionSnapshot) async throws -> Trove.Enrollment? {
        let values: [Trove.Enrollment]
        if let transport { values = try await transport.list(session) } else {
            values = try await api.requireClient(for: session).getParticipantEnrollments(.init()).ok.body.json
        }
        guard isCurrent(session) else { throw CancellationError() }
        guard let enrollment = values.first(where: { $0.id.lowercased() == enrollmentId.lowercased() }) else {
            throw EnrollmentModelError.enrollmentStateUnavailable
        }
        try await stopConfirmedClosures(values, for: session)
        guard isCurrent(session) else { throw CancellationError() }
        resolveEnrollments(values)
        return enrollment.withdrawnAt == nil ? nil : enrollment
    }

    func isWithdrawalPending(for enrollment: Trove.Enrollment) -> Bool {
        enrollment.withdrawnAt == nil && enrollment.studyExecution != .closed
            && isCollectionStopped(enrollmentId: enrollment.id)
    }

    func activeEnrollment(forStudy studyId: String) -> Trove.Enrollment? {
        collectingEnrollment(forStudy: studyId).flatMap { ($0.endsAt.map { Date() < $0 } ?? true) ? $0 : nil }
    }

    /// The enrollment whose study still accepts its data. After the enrollment end, that is only data from before the end.
    func collectingEnrollment(forStudy studyId: String) -> Trove.Enrollment? {
        latestEnrollment(forStudy: studyId).flatMap { $0.withdrawnAt == nil && $0.studyExecution != .closed ? $0 : nil }
    }

    func collectionStatus(for enrollment: Trove.Enrollment, at now: Date = .now) -> ParticipantCollectionStatus {
        .init(
            confirmedWithdrawal: enrollment.withdrawnAt != nil,
            confirmedClosure: enrollment.studyExecution == .closed,
            locallyStopped: isCollectionStopped(enrollmentId: enrollment.id),
            endsAt: enrollment.endsAt,
            now: now
        )
    }

    func collectionStatus(for collection: ParticipantCollectionState.Collection, at now: Date = .now) -> ParticipantCollectionStatus {
        let enrollment = state.value?.first {
            $0.id.lowercased() == collection.id.lowercased() && $0.studyId.lowercased() == collection.plan.studyId.lowercased()
        }
        return .init(
            confirmedWithdrawal: enrollment?.withdrawnAt != nil,
            confirmedClosure: enrollment?.studyExecution == .closed || collection.plan.studyExecution == .closed,
            locallyStopped: collection.isStopped || isCollectionStopped(enrollmentId: collection.id),
            endsAt: enrollment?.endsAt ?? collection.plan.endsAt,
            now: now
        )
    }

    /// A complete collection refresh removes terminal plans from saved settings. Keep
    /// confirmed closed enrollments visible in the current account's enrollment list.
    func closedEnrollments(excluding collections: [ParticipantCollectionState.Collection]) -> [Trove.Enrollment] {
        (state.value ?? []).filter { enrollment in
            enrollment.studyExecution == .closed && !collections.contains {
                $0.id.lowercased() == enrollment.id.lowercased() && $0.plan.studyId.lowercased() == enrollment.studyId.lowercased()
            }
        }
    }

    func latestEnrollment(forStudy studyId: String) -> Trove.Enrollment? {
        guard let items = state.value else {
            return nil
        }
        return items
            .filter { $0.studyId == studyId }
            .max(by: { $0.enrolledAt < $1.enrolledAt })
    }

    private func store(_ enrollment: Trove.Enrollment) {
        var items = storedState.value ?? []
        if let index = items.firstIndex(where: { $0.id == enrollment.id }) {
            items[index] = enrollment
        } else {
            items.append(enrollment)
        }
        resolveEnrollments(items)
    }

    @discardableResult
    func synchronizeSession() -> KeycloakSessionSnapshot? {
        let session = currentSession
        if session != storedSession {
            invalidateSession()
            storedSession = session
        }
        return session
    }

    private func isCurrent(_ session: KeycloakSessionSnapshot) -> Bool {
        currentSession == session && storedSession == session
    }

    private func mutate(
        requiresLoadedState: Bool = true, _ operation: @MainActor (KeycloakSessionSnapshot) async throws -> Trove.Enrollment
    ) async throws {
        guard let session = synchronizeSession(),
              !requiresLoadedState || storedState.value != nil && (storedState.isLoaded || storedState.isLoading) else {
            throw EnrollmentModelError.enrollmentStateUnavailable
        }
        guard mutationID == nil else {
            throw EnrollmentModelError.mutationInProgress
        }
        let identifier = UUID()
        mutationID = identifier
        refreshID = nil
        storedState.cancelLoading()
        defer {
            if mutationID == identifier { mutationID = nil }
        }
        do {
            try Task.checkCancellation()
            let enrollment = try await operation(session)
            guard isCurrent(session), mutationID == identifier else {
                throw CancellationError()
            }
            // A received server result remains authoritative even if the view task was cancelled.
            store(enrollment)
        } catch {
            guard isCurrent(session), mutationID == identifier else {
                throw CancellationError()
            }
            storedState.reject(with: error)
            throw error
        }
    }
}


extension EnrollmentModel {
    /// The participant's withdrawal and one that is sent again share one request, because the server refuses the second.
    private func sendWithdrawal(enrollmentId: String, for session: KeycloakSessionSnapshot) async throws -> Trove.Enrollment {
        let enrollmentID = enrollmentId.lowercased()
        if let sent = sentWithdrawals[enrollmentID] {
            return try await sent.value
        }
        let task = Task { @MainActor in
            if let transport {
                return try await transport.withdraw(session, enrollmentId)
            }
            return try await api.requireClient(for: session).postParticipantEnrollmentsEnrollmentIdWithdraw(
                .init(path: .init(enrollmentId: enrollmentId))
            ).ok.body.json
        }
        sentWithdrawals[enrollmentID] = task
        defer {
            if sentWithdrawals[enrollmentID] == task { sentWithdrawals[enrollmentID] = nil }
        }
        return try await task.value
    }

    /// A local stop without a confirmed closure or withdrawal is a withdrawal the participant requested and the server
    /// has not confirmed. A failed attempt leaves it pending for the next refresh. Other actions stay available meanwhile.
    private func resendWithdrawals(_ stopped: Set<String>, for session: KeycloakSessionSnapshot) async {
        for enrollment in storedState.value ?? [] where stopped.contains(enrollment.id.lowercased()) && isWithdrawalPending(for: enrollment) {
            guard isCurrent(session), !Task.isCancelled else {
                return
            }
            let confirmed = try? await sendWithdrawal(enrollmentId: enrollment.id, for: session)
            guard isCurrent(session) else {
                return
            }
            if let confirmed {
                // A listing requested before the confirmation can still show the enrollment as active.
                refreshID = nil
                store(confirmed)
            }
        }
    }

    private func stoppedEnrollments(for session: KeycloakSessionSnapshot) async throws -> Set<String> {
        if let transport {
            return try await transport.stoppedEnrollments(session)
        }
        return try await api.stoppedEnrollments(for: session)
    }

    /// Restrictive stops share the one HealthDataModel operation. Concurrent callers join an identical
    /// stop or wait before starting a different one, including explicit withdrawal.
    private func stopCollection(enrollmentId: String, for session: KeycloakSessionSnapshot, confirmedClosure: Bool = false) async throws {
        let enrollmentID = enrollmentId.lowercased()
        while let pending = pendingStop {
            guard isCurrent(session) else { throw CancellationError() }
            if pending.enrollmentID == enrollmentID {
                try await pending.task.value
                try checkStopSession(session, confirmedClosure: confirmedClosure)
                return
            }
            _ = await pending.task.result
            try checkStopSession(session, confirmedClosure: confirmedClosure)
        }
        try checkStopSession(session, confirmedClosure: confirmedClosure)
        if confirmedClosure && storedCollectionStops.contains(enrollmentID) {
            return
        }
        let id = UUID()
        let task = Task { @MainActor in
            defer {
                if pendingStop?.id == id { pendingStop = nil }
            }
            try Task.checkCancellation()
            guard isCurrent(session) else { throw CancellationError() }
            if let transport {
                try await transport.stopCollection(session, enrollmentId)
            } else {
                try await healthData.stopCollection(enrollmentId: enrollmentId, for: session)
            }
            guard isCurrent(session) else { throw CancellationError() }
            storedCollectionStops.insert(enrollmentID)
        }
        pendingStop = .init(id: id, enrollmentID: enrollmentID, task: task)
        try await task.value
        try checkStopSession(session, confirmedClosure: confirmedClosure)
    }

    private func checkStopSession(_ session: KeycloakSessionSnapshot, confirmedClosure: Bool) throws {
        guard isCurrent(session) else { throw CancellationError() }
        if !confirmedClosure { try Task.checkCancellation() }
    }

    /// Retain only irreversible facts from a terminal response. A stale response cannot replace the
    /// latest enrollment metadata or change the newer presentation request's loading/error state.
    private func retainingClosures(in values: [Trove.Enrollment], from evidence: [Trove.Enrollment]) -> [Trove.Enrollment] {
        var result = values
        for closed in evidence where closed.studyExecution == .closed {
            if let index = result.firstIndex(where: {
                $0.id.lowercased() == closed.id.lowercased() && $0.studyId.lowercased() == closed.studyId.lowercased()
            }) {
                result[index].studyExecution = .closed
                result[index].withdrawnAt = result[index].withdrawnAt ?? closed.withdrawnAt
            } else {
                result.append(closed)
            }
        }
        return result
    }

    private func resolveEnrollments(_ enrollments: [Trove.Enrollment]) {
        storedState.resolve(with: retainingClosures(in: enrollments, from: storedState.value ?? []))
    }

    private func retainConfirmedClosures(_ closures: [Trove.Enrollment]) {
        let retained = retainingClosures(in: storedState.value ?? [], from: closures)
        switch storedState {
        case .loading:
            storedState = .loading(previous: retained)
        case .failed(let error, _):
            storedState = .failed(error: error, previous: retained)
        case .loaded:
            storedState.resolve(with: retained)
        case .idle:
            storedState = .failed(error: EnrollmentModelError.enrollmentStateUnavailable, previous: retained)
        }
    }

    /// This is a local acquisition restriction. Only delivery's exact server proof retires queued records.
    private func stopConfirmedClosures(_ enrollments: [Trove.Enrollment], for session: KeycloakSessionSnapshot) async throws {
        guard isCurrent(session) else { throw CancellationError() }
        let closures = enrollments.filter { $0.studyExecution == .closed }
        if !closures.isEmpty { retainConfirmedClosures(closures) }
        // Retry any previously confirmed closure whose local stop failed. A received terminal result
        // remains authoritative if the presenting view disappears or a later observation is stale.
        let pending = (storedState.value ?? []).filter {
            $0.studyExecution == .closed && !storedCollectionStops.contains($0.id.lowercased())
        }
        var failure: (any Error)?
        for enrollment in pending {
            do {
                try await stopCollection(enrollmentId: enrollment.id, for: session, confirmedClosure: true)
            } catch {
                guard isCurrent(session) else { throw CancellationError() }
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }
}
