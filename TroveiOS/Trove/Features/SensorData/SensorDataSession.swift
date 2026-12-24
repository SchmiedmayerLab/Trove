//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveSensorKit
import GroveSensorKitFHIR
import SensorKit
import TroveAPIClient
import TroveSensorKit


/// Participates in HealthDataModel's serialized operation and existing account-scoped journal.
/// Uploads remain the responsibility of the shared delivery drainer after all acquisition finishes.
@MainActor
struct SensorDataSession {
    /// SensorKit deletes unread data after its retention time, so this has its own status instead of one that calls the data saved.
    enum ReadError: Error { case recordTooLarge }

    /// The sensors of this build that an accepted window lets the app read, and those an ongoing enrollment records.
    private struct Selection {
        let readable: [SensorKitCollectionSource]
        let recorded: [SensorKitCollectionSource]
        /// An ongoing enrollment asks for a sensor this build is not configured for.
        let isIncomplete: Bool

        init(_ snapshot: ParticipantCollectionSnapshot?, configured: [SensorKitCollectionSource]) throws {
            let ongoing = try snapshot?.ongoing()
            let requested = SensorKitCollectionSource.allCases.filter { source in ongoing.map { source.isPermitted(by: $0) } == true }
            readable = configured.filter { source in snapshot.map { source.isPermitted(by: $0) } == true }
            recorded = requested.filter(configured.contains)
            isIncomplete = recorded.count != requested.count
        }
    }

    let api: TroveAPIModule
    let sensorKit: GroveSensorKit.SensorKit
    let session: KeycloakSessionSnapshot
    let steps: CollectionSteps
    /// Whether this pass also reads ended sensors that were read within the last day.
    let includesRecentlyRead: Bool
    var recording: SensorDataConfiguration.Recording = .system
    /// Returns whether the participant denied none of the sensors.
    var requestAccess: @MainActor (GroveSensorKit.SensorKit, [SensorKitCollectionSource]) async throws -> Bool = { sensorKit, sources in
        try await sensorKit.requestAccess(to: sources.compactMap(\.sensor)).denied.isEmpty
    }
    var startRecording: @MainActor (SensorKitCollectionSource) async throws -> Void = { try await $0.sensor?.startRecording() }

    func perform(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> HealthDataStatus? {
        try checkSession()
        let state = try await journal.collectionState()
        let selection = try Selection(state.snapshot, configured: recording.configured())
        let sources = try await Self.sources(in: journal)
        try checkSession()
        guard sources.count <= 1 else { throw EventDeliveryJournal.JournalError.sourceConflict }
        if action == .refreshPlans {
            return try await refreshExistingSource(sources.first, selected: selection.recorded, journal: journal)
        }
        if action != .sync, let source = sources.first {
            try await stopUnpermittedSensors(revoked: source.isRevoked, selected: selection.recorded)
            if source.isRevoked {
                return .revoked
            }
        }
        guard !selection.readable.isEmpty else {
            if selection.isIncomplete {
                return .sensorConfigurationRequired
            }
            return sources.isEmpty ? nil : .notAuthorized
        }
        var source = sources.first
        // An ended enrollment alone neither sets up a source nor asks for access.
        guard !selection.recorded.isEmpty || (source != nil && action != .requestAccess) else {
            return selection.isIncomplete ? .sensorConfigurationRequired : nil
        }
        if action == .setUp, source == nil {
            source = try await journal.createSource(localID: UUID(), queryDefinition: SensorKitSourceDefinition().encoded())
        }
        guard let existing = source else {
            return .notSetUp
        }
        return try await collect(action, selection: selection, source: existing, journal: journal)
    }

    private func collect(
        _ action: HealthDataModel.Action,
        selection: Selection,
        source: EventDeliveryJournal.SourceSetup,
        journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        let source = try await refreshedSource(source, action: action, journal: journal)
        if source.isRevoked {
            try await stopUnpermittedSensors(revoked: true, selected: selection.recorded)
        }
        guard source.binding != nil, !source.isRevoked else {
            return .revoked
        }
        let result = try await collect(action, selection: selection, localID: source.localID, journal: journal)
        return result == .ready && selection.isIncomplete ? .sensorConfigurationRequired : result
    }

    private func stopUnpermittedSensors(revoked: Bool, selected: [SensorKitCollectionSource]) async throws {
        // The journal's durable revocation remains authority even if a stop is interrupted.
        try await SensorDataConfiguration.stopRecording(
            configured: recording.configured(),
            retaining: selected,
            sourceRevoked: revoked,
            checkSession: { try checkSession() },
            stop: recording.stop
        )
    }

    private func refreshExistingSource(
        _ source: EventDeliveryJournal.SourceSetup?, selected: [SensorKitCollectionSource], journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus? {
        guard let source else {
            return nil
        }
        if source.isRevoked {
            return .revoked
        }
        let status = try await refreshAuthority(source, journal: journal)
        if status == .revoked {
            try await SensorDataConfiguration.stopRecording(configured: selected, checkSession: { try checkSession() }, stop: recording.stop)
        }
        return status
    }

    private func refreshAuthority(_ source: EventDeliveryJournal.SourceSetup, journal: EventDeliveryJournal) async throws -> HealthDataStatus? {
        guard source.binding != nil else {
            return nil
        }
        do {
            let current = try await synchronize(source.localID, journal: journal)
            try checkSession()
            return current.isRevoked ? .revoked : .ready
        } catch SourceRegistration.RegistrationError.unavailable {
            try checkSession()
            return .unavailable
        } catch SourceRegistration.RegistrationError.rejected(let status) where status == 429 || status >= 500 {
            try checkSession()
            return .unavailable
        }
    }

    private func collect(
        _ action: HealthDataModel.Action,
        selection: Selection,
        localID: UUID,
        journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        if action == .requestAccess {
            let isGranted = try await requestAccess(sensorKit, selection.recorded)
            try checkSession()
            guard isGranted else {
                return .permissionNeeded
            }
            for source in selection.recorded { try await startRecording(source) }
            return .permissionRequested
        }
        guard action == .sync || action == .capture else {
            return .ready
        }
        let isAuthorized = { (source: SensorKitCollectionSource) in source.sensor?.authorizationStatus == .authorized }
        let recorded = selection.recorded.filter(isAuthorized)
        for source in recorded { try await startRecording(source) }
        try checkSession()
        let acquisition = try SensorKitAcquisition(journal: journal, scope: journal.scope) {
            try await api.validateSession(session)
        }
        let application = try ApplicationDevice(bundle: .main)
        let host = try HostDevice.current()
        let build = "\(application.version)/\(application.build ?? "")"
        let snapshot = try await journal.collectionState().snapshot
        let sourceID = try await journal.sourceSetup(for: localID).binding.flatMap { UUID(uuidString: $0.source.id) }
        let caughtUp = try await Self.readEach(selection.readable.filter(isAuthorized), steps: steps) { source in
            let hasEnded = source.catalogEntry.flatMap { snapshot?.measurementEnd(ofSensorKitSource: $0.sourceToken) }.map { $0 <= .now } == true
            if hasEnded, !includesRecentlyRead, let sourceID,
               try await !journal.isEndedStreamDue(source.rawValue, sourceID: sourceID, application: build) {
                return true
            }
            let complete = try await source.catchUp(
                acquisition: acquisition, localID: localID, sensorKit: sensorKit, application: application, host: host
            )
            if hasEnded, complete, let sourceID {
                try await journal.recordEndedStreamRead(source.rawValue, sourceID: sourceID, application: build)
            }
            return complete
        }
        // One sensor without access does not hold back the others.
        guard recorded.count == selection.recorded.count else {
            return .permissionNeeded
        }
        return caughtUp ? .ready : .catchUpPending
    }

    private func refreshedSource(
        _ source: EventDeliveryJournal.SourceSetup, action: HealthDataModel.Action, journal: EventDeliveryJournal
    ) async throws -> EventDeliveryJournal.SourceSetup {
        guard action == .setUp || action == .sync else {
            return source
        }
        let tolerant = action == .sync
        do {
            return try await synchronize(source.localID, journal: journal)
        } catch SourceRegistration.RegistrationError.unavailable where tolerant {
            try checkSession()
            return source
        } catch SourceRegistration.RegistrationError.rejected(let status) where tolerant && (status == 429 || status >= 500) {
            try checkSession()
            return source
        }
    }

    private func synchronize(_ localID: UUID, journal: EventDeliveryJournal) async throws -> EventDeliveryJournal.SourceSetup {
        try await SourceRegistration.synchronize(
            journal: journal,
            scope: journal.scope,
            localID: localID,
            client: api.requireClient(for: session),
            repositoryKind: .sensorkit,
            validateSession: { try await api.validateSession(session) }
        )
    }

    private func checkSession() throws {
        try CollectionRefreshDeadline.check()
        try api.validateSession(session)
    }
}


extension SensorDataSession {
    struct RecordingRestrictions {
        let revoked: Bool
        let sensors: [SensorKitCollectionSource]
    }

    /// Reads one sensor after the other. A sensor that fails does not hold back the next one.
    /// Returns whether every sensor that could be read is caught up.
    static func readEach(
        _ sources: [SensorKitCollectionSource], steps: CollectionSteps, read: @MainActor (SensorKitCollectionSource) async throws -> Bool
    ) async throws -> Bool {
        var caughtUp = true
        for source in sources {
            let complete = try await steps.run {
                do {
                    return try await read(source)
                } catch EventDeliveryJournal.JournalError.recordTooLarge {
                    throw ReadError.recordTooLarge
                }
            }
            caughtUp = caughtUp && complete ?? true
        }
        return caughtUp
    }

    static func recordingRestrictions(
        in journal: EventDeliveryJournal,
        recording: SensorDataConfiguration.Recording,
        includeUnpermitted: Bool = false
    ) async throws -> RecordingRestrictions {
        if try await sources(in: journal).contains(where: \.isRevoked) {
            return .init(revoked: true, sensors: recording.configured())
        }
        let state = try await journal.collectionState()
        let restrict = includeUnpermitted || !state.stoppedEnrollmentIDs.isEmpty
        return try .init(revoked: false, sensors: restrict ? recording.unpermitted(retaining: state.snapshot) : [])
    }

    private static func sources(in journal: EventDeliveryJournal) async throws -> [EventDeliveryJournal.SourceSetup] {
        try await journal.sourceSetups().filter {
            $0.binding?.source.repositoryKind == .sensorkit || (try? SensorKitSourceDefinition(encoded: $0.queryDefinition)) != nil
        }
    }
}
