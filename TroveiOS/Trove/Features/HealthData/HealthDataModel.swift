//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Grove
import GroveHealthKit
import GroveSensorKit
import SwiftUI
import TroveAPIClient
import TroveSensorKit


/// The silent notification worker retains its original budget across API and device callbacks.
enum CollectionRefreshDeadline {
    @TaskLocal static var instant: ContinuousClock.Instant?

    static var isActive: Bool {
        !Task.isCancelled && instant.map { ContinuousClock.now < $0 } != false
    }

    static func check() throws {
        guard isActive else { throw CancellationError() }
    }
}


@MainActor
@Observable
final class HealthDataModel: Module, EnvironmentAccessible {
    /// `refreshPlans` refreshes collection authority without acquiring or uploading records.
    enum Action: Equatable {
        case saveAccountAttributes, refresh, setUp, requestAccess, reviewDocuments, sync, capture, refreshPlans
        /// A sync the participant started. It also reads ended streams that were read within the last day.
        case manualSync
    }

    enum WakeContext { case foreground, background }

    struct Transport {
        var session: @MainActor () -> KeycloakSessionSnapshot?
        var run: @MainActor (Action, KeycloakSessionSnapshot) async throws -> HealthDataStatus
        var savedCollections: @MainActor (KeycloakSessionSnapshot) async throws -> [ParticipantCollectionState.Collection] = { _ in [] }
        var stopCollection: @MainActor (String, KeycloakSessionSnapshot) async throws -> ParticipantCollectionSnapshot? = { _, _ in
            throw EventDeliveryJournal.JournalError.invalidConfiguration
        }
        var recording: SensorDataConfiguration.Recording = .init(configured: { [] }, stop: { _, _ in })
        var openRecordingJournal: @MainActor (EventDeliveryJournal.Scope) async throws -> EventDeliveryJournal? = { _ in nil }
    }

    @ObservationIgnored @Dependency(TroveAPIModule.self) private var api
    @ObservationIgnored @Dependency(GroveHealthKit.HealthKit.self) private var healthKit
    @ObservationIgnored @Dependency(GroveSensorKit.SensorKit.self) private var sensorKit
    @ObservationIgnored private let transport: Transport?
    @ObservationIgnored private let waitForCaptureDeadline: @Sendable () async -> Void
    @ObservationIgnored private var operationTask: Task<HealthDataStatus?, Never>?
    @ObservationIgnored private var operationSession: KeycloakSessionSnapshot?
    @ObservationIgnored private var operationAction: Action?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var session: KeycloakSessionSnapshot?
    private var operationID: UUID?
    private var collectionGeneration = UUID()
    private var pendingWithdrawal: KeycloakSessionSnapshot?
    private var storedAccountStatus: HealthDataStatus?
    private var storedStatus: HealthDataStatus = .signedOut
    private var settingsSession: KeycloakSessionSnapshot?
    private var settingsRequestID: UUID?
    private var storedSettings: LoadingState<[ParticipantCollectionState.Collection]> = .idle

    var status: HealthDataStatus { currentSession == session && session != nil ? storedStatus : .signedOut }
    var accountStatus: HealthDataStatus? { currentSession == session && session != nil ? storedAccountStatus : nil }
    var isSavingAttributes: Bool { isBusy && operationAction == .saveAccountAttributes }
    var isBusy: Bool {
        currentSession != nil && (currentSession == pendingWithdrawal || currentSession == operationSession && operationID != nil)
    }
    var isReviewingDocuments: Bool { isBusy && operationAction == .reviewDocuments }
    var sessionSnapshot: KeycloakSessionSnapshot? { currentSession }
    var savedCollections: LoadingState<[ParticipantCollectionState.Collection]> {
        currentSession != nil && currentSession == settingsSession ? storedSettings : .idle
    }
    var needsAutomaticRetry: Bool { isBusy || [.waiting, .catchUpPending, .refreshNeeded, .unavailable].contains(status) }

    private var currentSession: KeycloakSessionSnapshot? {
        if let transport {
            return transport.session()
        }
        return api.sessionSnapshot
    }

    init(
        transport: Transport? = nil,
        waitForCaptureDeadline: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(20)) }
    ) {
        self.transport = transport
        self.waitForCaptureDeadline = waitForCaptureDeadline
    }

    func invalidateSession() {
        collectionGeneration = UUID()
        operationTask?.cancel()
        session = nil
        storedStatus = .signedOut
        storedAccountStatus = nil
        if settingsSession != currentSession {
            settingsSession = nil
            settingsRequestID = nil
            storedSettings = .idle
        }
        resumeWaiters()
    }

    /// A read-only local operation; failure must not be presented as an empty collection plan.
    func refreshCollectionSettings() async {
        guard let captured = currentSession else {
            return
        }
        if settingsSession != captured { storedSettings = .idle }
        settingsSession = captured
        let requestID = UUID()
        settingsRequestID = requestID
        storedSettings.beginLoading()
        do {
            let collections: [ParticipantCollectionState.Collection]
            if let transport { collections = try await transport.savedCollections(captured) } else {
                collections = try await api.savedCollections(for: captured)
            }
            guard currentSession == captured, settingsRequestID == requestID else {
                return
            }
            if Task.isCancelled { storedSettings.cancelLoading() } else { storedSettings.resolve(with: collections) }
        } catch {
            guard currentSession == captured, settingsRequestID == requestID else {
                return
            }
            if Task.isCancelled { storedSettings.cancelLoading() } else { storedSettings.reject(with: error) }
        }
    }

    func cancelDocumentReview() {
        guard isReviewingDocuments else {
            return
        }
        storedStatus = .documentReviewCancelled
        operationTask?.cancel()
    }

    func run(_ action: Action) async {
        guard let captured = currentSession else {
            invalidateSession()
            return
        }
        guard pendingWithdrawal != captured else {
            return
        }
        if session != captured { invalidateSession(); session = captured }
        // Repeated UI actions are ignored, but a replacement account waits for old cleanup.
        guard operationSession != captured || operationID == nil else {
            return
        }
        await perform(action, for: captured, generation: collectionGeneration)
    }

    /// The observer may acknowledge this wake only after this method returns. A wake
    /// arriving during a query needs a subsequent query, not a join on its earlier snapshot.
    func receiveHealthUpdate(for captured: KeycloakSessionSnapshot, context: WakeContext) async {
        guard !Task.isCancelled, currentSession == captured, pendingWithdrawal != captured else {
            return
        }
        if session != captured { invalidateSession(); session = captured }
        if context == .background, operationAction == .sync || operationAction == .manualSync {
            // Preserve uncertain delivery in the journal; capture must not sit behind an upload backlog.
            operationTask?.cancel()
        }
        let waitForDeadline = waitForCaptureDeadline
        let generation = collectionGeneration
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await self.perform(.capture, for: captured, generation: generation) }
            group.addTask { await waitForDeadline() }
            await group.next()
            group.cancelAll()
            // Structured scope waits for journal cleanup, even when the deadline wins.
            // Twenty seconds is our cancellation budget, not an OS execution guarantee.
        }
    }

    @discardableResult
    private func perform(_ action: Action, for captured: KeycloakSessionSnapshot, generation: UUID) async -> HealthDataStatus? {
        while operationTask != nil, currentSession == captured, !Task.isCancelled {
            await waitForOperation(for: captured)
        }
        guard CollectionRefreshDeadline.isActive, currentSession == captured, session == captured,
              collectionGeneration == generation, pendingWithdrawal != captured else {
            return nil
        }
        let identifier = UUID()
        operationID = identifier
        operationSession = captured
        operationAction = action
        let task = Task { @MainActor in
            defer { finishOperation(identifier) }
            return await execute(action, for: captured)
        }
        operationTask = task
        let status = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard currentSession == captured, collectionGeneration == generation, CollectionRefreshDeadline.isActive else {
            return nil
        }
        return status
    }

    private func execute(_ action: Action, for captured: KeycloakSessionSnapshot) async -> HealthDataStatus? {
        let result: HealthDataStatus
        do {
            try CollectionRefreshDeadline.check()
            if let transport {
                result = try await transport.run(action, captured)
            } else {
                result = try await HealthDataSession(api: api, healthKit: healthKit, sensorKit: sensorKit, session: captured).run(action)
            }
        } catch is CancellationError {
            return nil
        } catch {
            result = action == .saveAccountAttributes ? .init(accountSaveError: error) : .init(error: error)
        }
        guard CollectionRefreshDeadline.isActive, currentSession == captured, session == captured else {
            return nil
        }
        if action == .saveAccountAttributes {
            storedAccountStatus = result
        } else {
            storedStatus = result
        }
        return result
    }

    private func waitForOperation(for captured: KeycloakSessionSnapshot) async {
        let identifier = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || operationTask == nil || currentSession != captured {
                    continuation.resume()
                } else {
                    waiters[identifier] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: identifier)?.resume()
            }
        }
    }

    private func finishOperation(_ identifier: UUID) {
        guard operationID == identifier else {
            return
        }
        operationTask = nil
        operationID = nil
        operationSession = nil
        operationAction = nil
        resumeWaiters()
    }

    private func resumeWaiters() {
        let continuations = Array(waiters.values)
        waiters.removeAll()
        for continuation in continuations { continuation.resume() }
    }
}


extension HealthDataModel {
    func reconcileSensorRecording(
        for captured: KeycloakSessionSnapshot,
        recording: SensorDataConfiguration.Recording,
        checkSession: @MainActor @Sendable () throws -> Void
    ) async throws {
        let scope = EventDeliveryJournal.Scope(
            backend: Config.apiBaseURL.absoluteString, issuer: captured.issuer.absoluteString, subject: captured.subject
        )
        try checkSession()
        if let transport {
            try await reconcileSensorRecording(scope: scope, recording: recording, checkSession: checkSession) {
                try await transport.openRecordingJournal(scope)
            }
        } else {
            try await api.deliveryJournalGate.withAccess {
                try checkSession()
                try await reconcileSensorRecording(scope: scope, recording: recording, checkSession: checkSession) {
                    let root = try FileManager.default.url(
                        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
                    )
                    return try await HealthDataStorage.open(scope: scope, root: root, create: false)
                }
            }
        }
    }

    private func reconcileSensorRecording(
        scope: EventDeliveryJournal.Scope,
        recording: SensorDataConfiguration.Recording,
        checkSession: @MainActor @Sendable () throws -> Void,
        openJournal: () async throws -> EventDeliveryJournal?
    ) async throws {
        let targets: [SensorKitCollectionSource]
        do {
            if let journal = try await openJournal() {
                targets = try await startupRecordingTargets(in: journal, scope: scope, recording: recording, checkSession: checkSession)
            } else {
                targets = recording.configured()
            }
        } catch {
            try checkSession()
            if error is CancellationError { throw error }
            // Unreadable authority cannot justify leaving configured readers running.
            _ = try await recording.attemptStops(recording.configured(), checkSession: checkSession)
            throw error
        }
        // A reader acknowledgement failure says nothing about the accepted authority.
        if let failure = try await recording.attemptStops(targets, checkSession: checkSession) {
            throw failure
        }
    }

    private func startupRecordingTargets(
        in journal: EventDeliveryJournal,
        scope: EventDeliveryJournal.Scope,
        recording: SensorDataConfiguration.Recording,
        checkSession: @MainActor @Sendable () throws -> Void
    ) async throws -> [SensorKitCollectionSource] {
        do {
            try checkSession()
            guard journal.scope == scope else { throw EventDeliveryJournal.JournalError.wrongScope }
            let restrictions = try await SensorDataSession.recordingRestrictions(in: journal, recording: recording, includeUnpermitted: true)
            await journal.close()
            return restrictions.sensors
        } catch {
            await journal.close()
            throw error
        }
    }

    /// Exclude new passes while the current writer closes, then persist the local stop before HTTP.
    func stopCollection(enrollmentId: String, for captured: KeycloakSessionSnapshot) async throws {
        guard currentSession == captured else { throw CancellationError() }
        guard pendingWithdrawal != captured else { throw EventDeliveryJournal.JournalError.invalidConfiguration }
        if session != captured { invalidateSession(); session = captured }
        pendingWithdrawal = captured
        // A queued observer must remain invalid even after withdrawal finishes and clears the busy flag.
        collectionGeneration = UUID()
        operationTask?.cancel()
        defer {
            if pendingWithdrawal == captured { pendingWithdrawal = nil }
            resumeWaiters()
        }
        while operationTask != nil, currentSession == captured, !Task.isCancelled {
            await waitForOperation(for: captured)
        }
        try Task.checkCancellation()
        guard currentSession == captured else { throw CancellationError() }
        try await persistStop(enrollmentId: enrollmentId, for: captured)
        try checkWithdrawalSession(captured)
        session = captured
        storedStatus = .refreshNeeded
    }

    private func persistStop(enrollmentId: String, for captured: KeycloakSessionSnapshot) async throws {
        let snapshot: ParticipantCollectionSnapshot?
        if let transport {
            snapshot = try await transport.stopCollection(enrollmentId, captured)
        } else {
            snapshot = try await api.stopCollection(enrollmentId: enrollmentId, for: captured)
        }
        // Stop device recording after the durable withdrawal. Each stop can suspend.
        try checkWithdrawalSession(captured)
        storedStatus = .refreshNeeded
        do {
            try await (transport?.recording ?? .system).stopUnpermitted(retaining: snapshot) { try checkWithdrawalSession(captured) }
        } catch {
            if currentSession == captured, !(error is CancellationError) { storedStatus = .blocked }
            throw error
        }
    }

    private func checkWithdrawalSession(_ captured: KeycloakSessionSnapshot) throws {
        try Task.checkCancellation()
        guard currentSession == captured, pendingWithdrawal == captured else { throw CancellationError() }
    }
}

extension HealthDataModel {
    /// A background opportunity or refresh notification. Waits for a running operation instead of dropping
    /// the request, so a remote change learned during a capture pass is still applied.
    func refreshPlansInBackground(for captured: KeycloakSessionSnapshot) async -> HealthDataStatus? {
        guard CollectionRefreshDeadline.isActive, currentSession == captured, pendingWithdrawal != captured else {
            return nil
        }
        if session != captured { invalidateSession(); session = captured }
        return await perform(.refreshPlans, for: captured, generation: collectionGeneration)
    }
}
