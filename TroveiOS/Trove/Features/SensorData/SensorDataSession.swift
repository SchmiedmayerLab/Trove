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
import SensorKit
import TroveAPIClient
import TroveSensorKit


/// Participates in HealthDataModel's serialized operation and existing account-scoped journal.
/// Uploads remain the responsibility of the shared delivery drainer after all acquisition finishes.
@MainActor
struct SensorDataSession {
    let api: TroveAPIModule
    let sensorKit: GroveSensorKit.SensorKit
    let session: KeycloakSessionSnapshot

    func perform(_ action: HealthDataModel.Action, journal: EventDeliveryJournal) async throws -> HealthDataStatus? {
        try checkSession()
        let state = try await journal.collectionState()
        let active = try state.snapshot?.active()
        let requested = active.map { snapshot in SensorKitCollectionSource.allCases.filter { $0.isPermitted(by: snapshot) } } ?? []
        let selected = requested.filter { SensorDataConfiguration.sources.contains($0) }
        let sources = try await Self.sources(in: journal)
        try checkSession()
        guard sources.count <= 1 else { throw EventDeliveryJournal.JournalError.sourceConflict }
        if action == .refreshPlans {
            return try await refreshExistingSource(sources.first, selected: selected, journal: journal)
        }
        if action != .sync, let source = sources.first {
            try await stopUnpermittedSensors(revoked: source.isRevoked, selected: selected)
            if source.isRevoked {
                return .revoked
            }
        }
        guard !selected.isEmpty else {
            if !requested.isEmpty {
                return .sensorConfigurationRequired
            }
            return sources.isEmpty ? nil : .notAuthorized
        }
        var source = sources.first
        if action == .setUp, source == nil {
            source = try await journal.createSource(localID: UUID(), queryDefinition: SensorKitSourceDefinition().encoded())
        }
        guard let existing = source else {
            return .notSetUp
        }
        source = try await refreshedSource(existing, action: action, journal: journal)
        if source?.isRevoked == true {
            try await stopUnpermittedSensors(revoked: true, selected: selected)
        }
        guard source?.binding != nil, source?.isRevoked != true else {
            return .revoked
        }
        let result = try await collect(action, selected: selected, localID: existing.localID, journal: journal)
        return result == .ready && selected.count != requested.count ? .sensorConfigurationRequired : result
    }

    private func stopUnpermittedSensors(revoked: Bool, selected: [SensorKitCollectionSource]) async throws {
        // The journal's durable revocation remains authority even if a stop is interrupted.
        try await SensorDataConfiguration.stopRecording(retaining: selected, sourceRevoked: revoked, checkSession: { try checkSession() })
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
            try await SensorDataConfiguration.stopRecording(configured: selected, checkSession: { try checkSession() })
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
        selected: [SensorKitCollectionSource],
        localID: UUID,
        journal: EventDeliveryJournal
    ) async throws -> HealthDataStatus {
        if action == .requestAccess {
            let result = try await sensorKit.requestAccess(to: selected.compactMap(\.sensor))
            try checkSession()
            guard result.denied.isEmpty else {
                return .permissionNeeded
            }
            for source in selected { try await source.sensor?.startRecording() }
            return .permissionRequested
        }
        guard action == .sync || action == .capture else {
            return .ready
        }
        guard selected.allSatisfy({ $0.sensor?.authorizationStatus == .authorized }) else {
            return .permissionNeeded
        }
        for source in selected { try await source.sensor?.startRecording() }
        try checkSession()
        let acquisition = try SensorKitAcquisition(journal: journal, scope: journal.scope) {
            try await api.validateSession(session)
        }
        var caughtUp = true
        let application = try ApplicationDevice(bundle: .main)
        let host = try HostDevice.current()
        for source in selected {
            let complete = try await source.catchUp(
                acquisition: acquisition, localID: localID, sensorKit: sensorKit, application: application, host: host
            )
            caughtUp = caughtUp && complete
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
