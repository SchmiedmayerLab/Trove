//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveHealthKit
import GroveSensorKit
import HealthKit
import TroveAPIClient
import TroveHealthKit
import TroveSensorKit


/// One native collection operation with a captured account.
@MainActor
struct HealthDataSession {
    let api: TroveAPIModule
    let healthKit: GroveHealthKit.HealthKit
    let sensorKit: GroveSensorKit.SensorKit
    let session: KeycloakSessionSnapshot
    var includesRecentlyRead = false
    /// Replaces the sensor reader in tests, because the Simulator records no sensors.
    var readSensors: (@MainActor (CollectionSteps) async throws -> HealthDataStatus?)?

    private var scope: EventDeliveryJournal.Scope {
        .init(backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject)
    }

    func run(_ action: HealthDataModel.Action) async throws -> HealthDataStatus {
        var operation = self
        operation.includesRecentlyRead = action == .manualSync
        return try await api.deliveryJournalGate.withAccess { [operation] in
            try await operation.runWithJournal(action == .manualSync ? .sync : action)
        }
    }

    private func runWithJournal(_ action: HealthDataModel.Action) async throws -> HealthDataStatus {
        try checkSession()
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        guard let journal = try await HealthDataStorage.open(scope: scope, root: root, create: action == .setUp) else {
            if action == .saveAccountAttributes {
                let key = try HealthDataStorage.directory(for: scope, root: root).lastPathComponent
                return try await saveAccountAttributes(installation: AccountAttributeInstallation.resolveWithoutCollection(scope: key), key: key)
            }
            return .notSetUp
        }
        do {
            try checkSession()
            let result = try await perform(action, journal: journal)
            await journal.close()
            try checkSession()
            return result
        } catch {
            await journal.close()
            throw error
        }
    }

    func perform(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> HealthDataStatus {
        if action == .saveAccountAttributes {
            return try await saveAccountAttributes(in: journal)
        }
        let steps = CollectionSteps(isolating: action == .sync || action == .capture) { try checkSession() }
        let (refreshed, statuses) = try await steps.collect(in: journal, uploading: action == .sync) {
            try await Self.runCollectionAdapters(
                action,
                journal: journal,
                recording: .system,
                authority: .init(
                    scope: scope,
                    checkSession: { try checkSession() },
                    // The retained plans stay authoritative after a failed refresh.
                    discover: { try await steps.run { try await refreshPlansIfNeeded(action, journal: journal) } ?? false },
                    makeClient: { try api.requireClient(for: session) }
                ),
                adapters: { try await adapterStatuses(action, journal: journal, sensorRevoked: $0, steps: steps) }
            )
        } upload: {
            _ = try await api.makeDeliveryDrainer(journal: journal, for: session).drain(limit: 128)
        } ?? (false, [])
        let pending = try await journal.pendingDeliveryIDs(limit: 128)
        for id in pending {
            if case .blocked = try await journal.status(for: id) {
                return .blocked
            }
        }
        if action == .refreshPlans, !refreshed || statuses.contains(.unavailable) {
            return .unavailable
        }
        return HealthDataStatus.combining(statuses, pending: !pending.isEmpty, synchronized: action == .sync && refreshed)
    }
}


extension HealthDataSession {
    struct CollectionAuthority {
        let scope: EventDeliveryJournal.Scope
        let checkSession: @MainActor @Sendable () throws -> Void
        let discover: () async throws -> Bool
        let makeClient: () throws -> any APIProtocol

        /// The journal contains the bound install identities. Refresh never registers a replacement.
        @MainActor
        func refreshBoundInstallations(in journal: EventDeliveryJournal) async throws -> Bool {
            try checkSession()
            guard journal.scope == scope else { throw EventDeliveryJournal.JournalError.wrongScope }
            let setups = try await journal.sourceSetups()
            try checkSession()
            var sensorRevoked = false
            for kind: Components.Schemas.NativeSourceRepository in [.sensorkit, .healthkit] {
                for setup in setups where setup.binding?.source.repositoryKind == kind && !setup.isRevoked {
                    try checkSession()
                    let refreshed: EventDeliveryJournal.SourceSetup
                    do {
                        refreshed = try await SourceRegistration.synchronize(
                            journal: journal,
                            scope: scope,
                            localID: setup.localID,
                            client: makeClient(),
                            repositoryKind: kind,
                            validateSession: { try await checkSession() }
                        )
                    } catch {
                        try checkSession()
                        if error is CancellationError { throw error }
                        continue
                    }
                    try checkSession()
                    if kind == .sensorkit, refreshed.isRevoked {
                        sensorRevoked = true
                    }
                }
            }
            return sensorRevoked
        }
    }

    /// The streams whose every read type the participant was asked about. HealthKit fails a query for any other type.
    static func streamsWithRequestedAccess(
        _ streams: [HealthKitQueryDefinition.Stream], wasRequested: (Set<HKObjectType>) async -> Bool
    ) async throws -> Set<HealthKitQueryDefinition.Stream> {
        let types = try streams.map { try (stream: $0, types: HealthKitAcquisition.readTypes(for: $0)) }
        if await wasRequested(Set(types.flatMap(\.types))) {
            return Set(streams)
        }
        var requested: Set<HealthKitQueryDefinition.Stream> = []
        for entry in types {
            guard await wasRequested(Set(entry.types)) else {
                continue
            }
            requested.insert(entry.stream)
        }
        return requested
    }

    static func runCollectionAdapters(
        _ action: HealthDataModel.Action,
        journal: EventDeliveryJournal,
        recording: SensorDataConfiguration.Recording,
        authority: CollectionAuthority,
        adapters: (_ sensorRevoked: Bool) async throws -> [HealthDataStatus]
    ) async throws -> (Bool, [HealthDataStatus]) {
        let checkSession = authority.checkSession
        try checkSession()
        guard journal.scope == authority.scope else { throw EventDeliveryJournal.JournalError.wrongScope }
        let reconcileEveryReader = action == .sync || action == .refreshPlans
        let known = try await SensorDataSession.recordingRestrictions(
            in: journal, recording: recording, includeUnpermitted: reconcileEveryReader
        )
        let stopFailure = try await recording.attemptStops(known.sensors, checkSession: checkSession)
        let discovery: Result<Bool, any Error>
        do {
            discovery = .success(try await authority.discover())
        } catch {
            try checkSession()
            if error is CancellationError { throw error }
            discovery = .failure(error)
        }
        try checkSession()

        let updated = try await SensorDataSession.recordingRestrictions(
            in: journal, recording: recording, includeUnpermitted: reconcileEveryReader
        )
        let additional = updated.sensors.filter { !known.sensors.contains($0) }
        let additionalFailure = try await recording.attemptStops(additional, checkSession: checkSession)
        if let failure = stopFailure ?? additionalFailure {
            if reconcileEveryReader || action == .setUp, try await authority.refreshBoundInstallations(in: journal) {
                let attempted = Set(known.sensors + additional)
                let remaining = recording.configured().filter { !attempted.contains($0) }
                _ = try await recording.attemptStops(remaining, checkSession: checkSession)
            }
            throw failure
        }
        let refreshed = try discovery.get()
        return (refreshed, try await adapters(updated.revoked))
    }

    private func adapterStatuses(
        _ action: HealthDataModel.Action, journal: EventDeliveryJournal, sensorRevoked: Bool, steps: CollectionSteps
    ) async throws -> [HealthDataStatus] {
        var statuses: [HealthDataStatus] = []
        if HKHealthStore.isHealthDataAvailable(),
           let result = try await steps.run({ try await healthKitStatus(action, journal: journal) }), let status = result {
            statuses.append(status)
        }
        try checkSession()
        if sensorRevoked {
            statuses.append(.revoked)
        } else if readSensors != nil || GroveSensorKit.SensorKit.isAvailable {
            if let status = try await performSensorKit(action, journal: journal, steps: steps) { statuses.append(status) }
        } else if try await journal.collectionState().snapshot?.ongoing().permitsSensorKitAcquisition == true {
            statuses.append(.sensorConfigurationRequired)
        }
        return statuses
    }

    private func healthKitStatus(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> HealthDataStatus? {
        do {
            return try await performHealthKit(action, journal: journal)
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            return .revoked
        }
    }

    private func performSensorKit(
        _ action: HealthDataModel.Action, journal: EventDeliveryJournal, steps: CollectionSteps
    ) async throws -> HealthDataStatus? {
        do {
            if let readSensors {
                return try await readSensors(steps)
            }
            return try await SensorDataSession(
                api: api, sensorKit: sensorKit, session: session, steps: steps, includesRecentlyRead: includesRecentlyRead
            ).perform(action, journal: journal)
        } catch EventDeliveryJournal.JournalError.capacityExceeded {
            return .storageFull
        } catch ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized {
            return .notAuthorized
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            return .revoked
        }
    }

    private func refreshPlansIfNeeded(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> Bool {
        guard action == .setUp || action == .sync || action == .refreshPlans else {
            return false
        }
        do {
            try await api.refreshCollectionPlans(journal: journal, for: session)
            try checkSession()
            return true
        } catch ParticipantCollectionRefresh.RefreshError.unavailable where action == .sync || action == .refreshPlans {
            try checkSession()
            return false
        }
    }

    private func performHealthKit(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> HealthDataStatus? {
        let acquisition = try api.makeHealthKitAcquisition(journal: journal, for: session)
        var sources = try await AccountAttributeInstallation.collectionSources(in: journal)
        if sources.isEmpty {
            // A setup attempt fetches fresh authority after consent, even if an earlier discovery was empty.
            if action == .refresh {
                return .notSetUp
            }
            // An ended enrollment alone sets up nothing on a device that never collected for it.
            if try await ongoingStreams(journal).isEmpty {
                return nil
            }
        }
        try checkSession()
        guard sources.count <= 1 else { throw EventDeliveryJournal.JournalError.sourceConflict }
        if action == .setUp, sources.isEmpty {
            let definition = try await acquisition.prepareQueryDefinition()
            try checkSession()
            sources = [try await AccountAttributeInstallation.createCollectionSource(in: journal, definition: definition)]
        }
        guard let source = sources.first else {
            return .notSetUp
        }
        if action == .refresh {
            return try await queueStatus(journal, source: source)
        }
        try AccountAttributeInstallation.checkCollectionSource(source, in: journal)
        if action == .refreshPlans {
            return try await refreshHealthKitPlans(for: source, journal: journal)
        }
        if action == .setUp {
            let restored = try await api.synchronizeSource(localID: source.localID, journal: journal, for: session)
            return try await queueStatus(journal, source: restored)
        }
        if action == .requestAccess {
            return try await requestHealthKitAccess(acquisition: acquisition, source: source, journal: journal)
        }
        return try await collect(action, acquisition: acquisition, source: source, journal: journal)
    }

    private func requestHealthKitAccess(
        acquisition: HealthKitAcquisition, source: EventDeliveryJournal.SourceSetup, journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        _ = try await acquisition.prepareQueryDefinition()
        try checkSession()
        guard source.binding != nil else {
            return .revoked
        }
        let streams = try await ongoingStreams(journal)
        let types = try streams.flatMap { try HealthKitAcquisition.readTypes(for: $0) }
        try await healthKit.askForAuthorization(for: .init(read: types))
        try checkSession()
        return .permissionRequested
    }

    private func refreshHealthKitPlans(
        for source: EventDeliveryJournal.SourceSetup, journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        guard source.binding != nil, !source.isRevoked else {
            return source.isRevoked ? .revoked : .notSetUp
        }
        let refreshed = try await refreshAuthority(journal, localID: source.localID)
        let current = try await journal.sourceSetup(for: source.localID)
        return refreshed ? try await queueStatus(journal, source: current) : .unavailable
    }

    private func collect(
        _ action: HealthDataModel.Action,
        acquisition: HealthKitAcquisition,
        source: EventDeliveryJournal.SourceSetup,
        journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        // Background observer capture is entirely local. Foreground sync refreshes once;
        // an unavailable network cannot prevent capture under a previously accepted plan.
        let refreshed = action == .sync ? try await refreshAuthority(journal, localID: source.localID) : false
        try checkSession()
        let currentSource = try await journal.sourceSetup(for: source.localID)
        var progress = HealthKitAcquisition.Progress.caughtUp
        var collectionStatus: HealthDataStatus?
        do {
            try AccountAttributeInstallation.checkCollectionSource(currentSource, in: journal)
            let accepted = try await journal.collectionState().snapshot?.acquisitionStreams ?? []
            let readable = try await Self.streamsWithRequestedAccess(accepted) { await healthKit.didAskForAuthorization(toRead: $0) }
            try checkSession()
            if !readable.isEmpty || accepted.isEmpty {
                progress = try await acquisition.catchUp(
                    localID: source.localID,
                    healthKit: healthKit,
                    streams: readable,
                    reviewDocuments: action == .reviewDocuments,
                    includingRecentlyRead: includesRecentlyRead
                )
            }
            // Only an ongoing enrollment asks for access. What it still lacks does not hold back the other streams.
            if try await !readable.isSuperset(of: ongoingStreams(journal)) { collectionStatus = .permissionNeeded }
        } catch EventDeliveryJournal.JournalError.capacityExceeded {
            // Preserve the uncommitted page. Delivery can free space without resetting its anchor.
            progress = .needsAnotherPass
        } catch ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized {
            collectionStatus = .notAuthorized
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            collectionStatus = .revoked
        }
        let status = try await queueStatus(journal, source: currentSource, finished: action == .sync && refreshed, progress: progress)
        if status == .blocked {
            return status
        }
        if let collectionStatus {
            return collectionStatus
        }
        return action == .sync && !refreshed && status == .ready ? .unavailable : status
    }

    private func refreshAuthority(_ journal: EventDeliveryJournal, localID: UUID) async throws -> Bool {
        do {
            _ = try await api.synchronizeSource(localID: localID, journal: journal, for: session)
            try checkSession()
            return true
        } catch SourceRegistration.RegistrationError.unavailable {
            try checkSession()
            return false
        } catch SourceRegistration.RegistrationError.rejected(let status) where status == 429 || status >= 500 {
            try checkSession()
            return false
        } catch ParticipantCollectionRefresh.RefreshError.unavailable {
            try checkSession()
            return false
        }
    }

    private func ongoingStreams(_ journal: EventDeliveryJournal) async throws -> [HealthKitQueryDefinition.Stream] {
        let state = try await journal.collectionState()
        return try state.snapshot?.ongoing().acquisitionStreams ?? []
    }

    private func queueStatus(
        _ journal: EventDeliveryJournal,
        source: EventDeliveryJournal.SourceSetup,
        finished: Bool = false,
        progress: HealthKitAcquisition.Progress = .caughtUp
    ) async throws -> HealthDataStatus {
        do {
            try AccountAttributeInstallation.checkCollectionSource(source, in: journal)
        } catch EventDeliveryJournal.JournalError.sourceRevoked {
            return .revoked
        }
        let pending = try await journal.pendingDeliveryIDs(limit: 128)
        for id in pending {
            if case .blocked = try await journal.status(for: id) {
                return .blocked
            }
        }
        if progress == .needsAnotherPass {
            return .catchUpPending
        }
        return pending.isEmpty ? (finished ? .syncFinished : .ready) : .waiting
    }
}
