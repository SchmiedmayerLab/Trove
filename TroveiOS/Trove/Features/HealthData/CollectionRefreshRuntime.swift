//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import BackgroundTasks
import Grove
import GroveNotifications
import Network
import Observation
import TroveAPIClient
import UIKit


/// Refreshes collection plans and source authority outside a foreground sync: at background opportunities that
/// have network connectivity, and when the server's content-free notification asks for it. Both run the same
/// `refreshPlans` operation as the foreground refresh, so they keep accepted plans when discovery fails and
/// never undo a local stop. iOS decides when either runs; neither is a delivery guarantee.
@MainActor
@Observable
final class CollectionRefreshRuntime: Module, EnvironmentAccessible, NotificationHandler, NotificationTokenHandler {
    /// One background opportunity. Production wraps a `BGProcessingTask`.
    struct BackgroundRun {
        let setExpirationHandler: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
        let complete: @MainActor (Bool) -> Void
    }

    struct Scheduler {
        var register: @MainActor (@escaping @MainActor (BackgroundRun) -> Void) -> Bool
        var submit: @MainActor (Date) throws -> Void
        var cancel: @MainActor () -> Void
    }

    struct Devices {
        /// Asks iOS for the device token, which arrives through `receiveUpdatedDeviceToken(_:)`.
        var requestToken: (@MainActor () -> Void)?
        var upload: @MainActor (String, KeycloakSessionSnapshot) async throws -> Void
        var connectivity: (@MainActor () -> AsyncStream<Bool>)?
    }

    /// Supplies previously confirmed ownership when an approved persistence adapter is available.
    struct RegistrationOwner {
        var load: @MainActor () throws -> String?
        var save: @MainActor (String, KeycloakSessionSnapshot) throws -> Void
    }

    private enum Connectivity { case unknown, offline, online }

    struct NotificationReceipt: Sendable {
        enum Recipient: Sendable {
            case restoring(owner: String)
            case session(KeycloakSessionSnapshot)
        }

        fileprivate let runtimeID: ObjectIdentifier
        fileprivate let deadline: ContinuousClock.Instant
        fileprivate let recipient: Recipient
    }

    @MainActor
    private final class PendingWake {
        let deadline: ContinuousClock.Instant
        let result = AsyncStream<BackgroundFetchResult>.makeStream()
        var recipient: NotificationReceipt.Recipient
        var timeout: Task<Void, Never>?
        var refresh: Task<Void, Never>?
        var token: String?

        init(deadline: ContinuousClock.Instant, recipient: NotificationReceipt.Recipient) {
            self.deadline = deadline
            self.recipient = recipient
        }
    }

    @TaskLocal static var receivedNotification: NotificationReceipt?
    static let backgroundTaskIdentifier = "org.trove.collection.refresh"
    /// The earliest next background opportunity after each run; iOS may start it later.
    static let backgroundInterval: TimeInterval = 15 * 60

    private static let failed: [HealthDataStatus] = [
        .blocked, .sensorRecordTooLarge, .unavailable, .storageFull, .refreshNeeded, .signedOut
    ]

    private let model: HealthDataModel
    private let scheduler: Scheduler
    private let devices: Devices
    private let now: @MainActor () -> Date
    private let wakeClock: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var started = false
    @ObservationIgnored private var backgroundRegistered = false
    @ObservationIgnored private var monitoring: Task<Void, Never>?
    @ObservationIgnored private var monitoringConnectivity: Task<Void, Never>?
    @ObservationIgnored private var backgroundPass: Task<Void, Never>?
    @ObservationIgnored private var deviceToken: String?
    @ObservationIgnored private var tokenRequestInFlight = false
    @ObservationIgnored private var retryTokenRequest = false
    @ObservationIgnored private var connectivity: Connectivity = .unknown
    @ObservationIgnored private var registered: (token: String, session: KeycloakSessionSnapshot)?
    @ObservationIgnored private var registration: Task<Void, Never>?
    @ObservationIgnored private var retryRegistration = false
    @ObservationIgnored private var observedSession: KeycloakSessionSnapshot?
    @ObservationIgnored private var pendingWake: PendingWake?
    private let registrationOwner: RegistrationOwner?
    private let restoration: @MainActor () -> KeycloakSessionLifecycle.Restoration
    private let waitForWakeDeadline: @Sendable (ContinuousClock.Instant) async -> Void

    init(
        model: HealthDataModel,
        devices: Devices,
        scheduler: Scheduler = .system,
        now: @escaping @MainActor () -> Date = { .now },
        registrationOwner: RegistrationOwner? = nil,
        restoration: @escaping @MainActor () -> KeycloakSessionLifecycle.Restoration = { .unavailable },
        wakeClock: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        waitForWakeDeadline: @escaping @Sendable (ContinuousClock.Instant) async -> Void = { try? await Task.sleep(until: $0, tolerance: .zero) }
    ) {
        self.model = model
        self.scheduler = scheduler
        self.devices = devices
        self.now = now
        self.registrationOwner = registrationOwner
        self.restoration = restoration
        self.wakeClock = wakeClock
        self.waitForWakeDeadline = waitForWakeDeadline
    }

    /// Called synchronously by the launch delegate: iOS requires background task registration before launch ends.
    func start() {
        guard !started else {
            return
        }
        started = true
        backgroundRegistered = scheduler.register { [weak self] run in
            guard let self else {
                run.complete(false)
                return
            }
            self.runBackground(run)
        }
        let sessions = Observations { [model, restoration] in (model.sessionSnapshot, restoration()) }
        monitoring = Task { @MainActor [weak self] in
            for await _ in sessions {
                guard let self else {
                    return
                }
                if self.synchronizeSession() != nil {
                    self.scheduleBackground()
                    self.requestDeviceToken()
                    self.registerDevice()
                } else {
                    self.scheduler.cancel()
                }
                self.advanceWake()
            }
        }
        monitorConnectivity()
    }

    func stop() async {
        started = false
        if let pendingWake { finishWake(pendingWake, with: .noData) }
        monitoring?.cancel()
        monitoringConnectivity?.cancel()
        backgroundPass?.cancel()
        registration?.cancel()
        await monitoring?.value
        await monitoringConnectivity?.value
        await backgroundPass?.value
        await registration?.value
        monitoring = nil
        monitoringConnectivity = nil
        backgroundPass = nil
        registration = nil
        registered = nil
        observedSession = nil
        retryRegistration = false
        tokenRequestInFlight = false
        retryTokenRequest = false
        connectivity = .unknown
        scheduler.cancel()
    }

    func receiveUpdatedDeviceToken(_ deviceToken: Data) {
        guard !deviceToken.isEmpty else {
            deviceTokenRegistrationFailed()
            return
        }
        tokenRequestInFlight = false
        retryTokenRequest = false
        self.deviceToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        registerDevice()
        advanceWake()
    }

    func deviceTokenRegistrationFailed() {
        guard tokenRequestInFlight else {
            return
        }
        tokenRequestInFlight = false
        let retry = retryTokenRequest
        retryTokenRequest = false
        if retry { requestDeviceToken() }
    }

    /// Bind the wake to the eligible recipient and budget before Grove schedules its handlers.
    func notificationReceipt(for remoteNotification: [AnyHashable: Any]) -> NotificationReceipt? {
        let deadline = wakeClock().advanced(by: .seconds(20))
        guard started, pendingWake == nil,
              let aps = remoteNotification["aps"] as? [String: Any], aps.count == 1, aps["content-available"] as? Int == 1,
              let recipient = wakeRecipient() else {
            return nil
        }
        return NotificationReceipt(runtimeID: ObjectIdentifier(self), deadline: deadline, recipient: recipient)
    }

    func receiveRemoteNotification(_ remoteNotification: [AnyHashable: Any]) async -> BackgroundFetchResult {
        guard started, !Task.isCancelled, pendingWake == nil, let receipt = Self.receivedNotification,
              receipt.runtimeID == ObjectIdentifier(self), wakeClock() < receipt.deadline else {
            return .noData
        }
        let deadline = receipt.deadline
        let wake = PendingWake(deadline: deadline, recipient: receipt.recipient)
        pendingWake = wake
        defer { finishWake(wake, with: .noData) }
        let wait = waitForWakeDeadline
        // The callback and its deadline must be able to finish while an OS operation is still unwinding.
        wake.timeout = Task { @MainActor [weak self, weak wake] in
            await wait(deadline)
            guard let wake, !Task.isCancelled else {
                return
            }
            self?.finishWake(wake, with: .noData)
        }
        advanceWake()
        if pendingWake === wake { registerDevice() }
        for await result in wake.result.stream {
            return !Task.isCancelled && wakeClock() < deadline ? result : .noData
        }
        return .noData
    }

    /// Retry on foreground activation, profile completion, restored connectivity or a network-required background run.
    func registrationOpportunity() {
        requestDeviceToken(retryIfInFlight: true)
        registerDevice(retryIfInFlight: true)
        advanceWake()
    }

    func runBackground(_ run: BackgroundRun) {
        guard started, backgroundPass == nil else {
            run.complete(false)
            return
        }
        scheduleBackground()
        registrationOpportunity()
        let session = model.sessionSnapshot
        let operation = Task { @MainActor [weak self] in
            let result = await self?.refresh(for: session)
            run.complete(result == .newData && !Task.isCancelled)
            self?.backgroundPass = nil
        }
        backgroundPass = operation
        run.setExpirationHandler { operation.cancel() }
    }

    private func refresh(for session: KeycloakSessionSnapshot?) async -> BackgroundFetchResult {
        guard let session, let status = await model.refreshPlansInBackground(for: session) else {
            return .noData
        }
        return Self.failed.contains(status) ? .failed : .newData
    }

    private func scheduleBackground() {
        guard started, backgroundRegistered, model.sessionSnapshot != nil else {
            return
        }
        // Scheduling can be unavailable or disabled; the next foreground sync still refreshes.
        try? scheduler.submit(now().addingTimeInterval(Self.backgroundInterval))
    }

    private func requestDeviceToken(retryIfInFlight: Bool = false) {
        guard started, model.sessionSnapshot != nil, deviceToken == nil, connectivity != .offline,
              let request = devices.requestToken else {
                  return
              }
        guard !tokenRequestInFlight else {
            retryTokenRequest = retryTokenRequest || retryIfInFlight
            return
        }
        tokenRequestInFlight = true
        request()
    }

    deinit {
        monitoring?.cancel()
        monitoringConnectivity?.cancel()
        backgroundPass?.cancel()
        registration?.cancel()
    }
}


extension CollectionRefreshRuntime {
    private static func accountKey(for session: KeycloakSessionSnapshot) -> String? {
        let scope = EventDeliveryJournal.Scope(
            backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject
        )
        return try? HealthDataStorage.directory(for: scope, root: URL(filePath: "/")).lastPathComponent
    }

    private func monitorConnectivity() {
        guard let changes = devices.connectivity?() else {
            return
        }
        monitoringConnectivity = Task { @MainActor [weak self] in
            for await connected in changes {
                guard let self else {
                    return
                }
                let previous = connectivity
                connectivity = connected ? .online : .offline
                if previous != .online, connected { registrationOpportunity() }
            }
        }
    }

    private func synchronizeSession() -> KeycloakSessionSnapshot? {
        let session = model.sessionSnapshot
        guard observedSession != session else {
            return session
        }
        observedSession = session
        registered = nil
        retryRegistration = false
        return session
    }

    private func wakeRecipient() -> NotificationReceipt.Recipient? {
        if let session = synchronizeSession(), isRegistered(session) {
            return .session(session)
        }
        guard let owner = try? registrationOwner?.load() else {
            return nil
        }
        switch restoration() {
        case .pending where model.sessionSnapshot == nil:
            return .restoring(owner: owner)
        case .restored(let session) where model.sessionSnapshot == session && Self.accountKey(for: session) == owner:
            return .session(session)
        default:
            return nil
        }
    }

    private func advanceWake() {
        guard let wake = pendingWake else {
            return
        }
        guard started, wakeClock() < wake.deadline else {
            finishWake(wake, with: .noData)
            return
        }
        if case .restoring(let owner) = wake.recipient {
            switch restoration() {
            case .pending where model.sessionSnapshot == nil:
                return
            case .restored(let session) where model.sessionSnapshot == session
                && Self.accountKey(for: session) == owner && (try? registrationOwner?.load()) == owner:
                wake.recipient = .session(session)
            default:
                finishWake(wake, with: .noData)
                return
            }
        }
        guard case .session(let session) = wake.recipient, model.sessionSnapshot == session,
              wake.token == nil || wake.token == deviceToken else {
            finishWake(wake, with: .noData)
            return
        }
        guard wake.refresh == nil, let token = deviceToken, isRegistered(session) else {
            return
        }
        wake.token = token
        let deadline = wake.deadline
        wake.refresh = Task { @MainActor [weak self, weak wake] in
            guard let self, let wake, self.pendingWake === wake else {
                return
            }
            guard !Task.isCancelled, wakeClock() < deadline, self.model.sessionSnapshot == session,
                  self.deviceToken == token, self.isRegistered(session) else {
                self.finishWake(wake, with: .noData)
                return
            }
            let result = await CollectionRefreshDeadline.$instant.withValue(deadline) {
                await self.refresh(for: session)
            }
            let current = self.model.sessionSnapshot == session && self.deviceToken == token && self.isRegistered(session)
            self.finishWake(wake, with: current && !Task.isCancelled && wakeClock() < deadline ? result : .noData)
        }
    }

    private func isRegistered(_ session: KeycloakSessionSnapshot) -> Bool {
        registered?.session == session && registered?.token == deviceToken
    }

    private func finishWake(_ wake: PendingWake, with result: BackgroundFetchResult) {
        guard pendingWake === wake else {
            return
        }
        pendingWake = nil
        wake.timeout?.cancel()
        wake.refresh?.cancel()
        wake.result.continuation.yield(result)
        wake.result.continuation.finish()
    }

    private func registerDevice(retryIfInFlight: Bool = false) {
        guard started, let session = synchronizeSession(), let token = deviceToken,
              registered.map({ $0.token != token || $0.session != session }) ?? true else {
            return
        }
        guard registration == nil else {
            retryRegistration = retryRegistration || retryIfInFlight
            return
        }
        registration = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            do {
                try Task.checkCancellation()
                guard model.sessionSnapshot == session, deviceToken == token else { throw CancellationError() }
                try await devices.upload(token, session)
                if model.sessionSnapshot == session, deviceToken == token, !Task.isCancelled {
                    if let registrationOwner {
                        guard let owner = Self.accountKey(for: session) else { throw CancellationError() }
                        try registrationOwner.save(owner, session)
                    }
                    registered = (token, session)
                    advanceWake()
                }
            } catch {
                // A failed attempt leaves this pair unconfirmed until another opportunity.
            }
            registration = nil
            let retry = retryRegistration || model.sessionSnapshot != session || deviceToken != token
            retryRegistration = false
            if retry { registerDevice() }
        }
    }
}


extension CollectionRefreshRuntime.Devices {
    static func requestSystemToken() {
        #if !targetEnvironment(simulator)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    static func systemConnectivity() -> AsyncStream<Bool> {
        AsyncStream { stream in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in stream.yield(path.status == .satisfied) }
            stream.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "org.trove.collection.connectivity"))
        }
    }
}


extension CollectionRefreshRuntime.Scheduler {
    static var system: Self {
        .init(
            register: { handler in
                BGTaskScheduler.shared.register(forTaskWithIdentifier: CollectionRefreshRuntime.backgroundTaskIdentifier, using: .main) { task in
                    MainActor.assumeIsolated {
                        handler(.init(
                            setExpirationHandler: { expire in task.expirationHandler = { Task { @MainActor in expire() } } },
                            complete: { task.setTaskCompleted(success: $0) }
                        ))
                    }
                }
            },
            submit: { earliest in
                let request = BGProcessingTaskRequest(identifier: CollectionRefreshRuntime.backgroundTaskIdentifier)
                request.earliestBeginDate = earliest
                // A refresh needs the server; an opportunity without connectivity cannot learn anything.
                request.requiresNetworkConnectivity = true
                request.requiresExternalPower = false
                try BGTaskScheduler.shared.submit(request)
            },
            cancel: { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: CollectionRefreshRuntime.backgroundTaskIdentifier) }
        )
    }
}
