//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveSensorKit
import TroveAPIClient
import TroveSensorKit


/// Deployment selection is narrower than the adapter inventory and must match the signed sensor grants.
enum SensorDataConfiguration {
    typealias Stop = @MainActor @Sendable (SensorKitCollectionSource, @MainActor @Sendable () throws -> Void) async throws -> Void

    struct Recording: Sendable {
        static let system = Self(configured: { sources }, stop: { try await stopAuthorizedSensor($0, checkSession: $1) })

        var configured: @MainActor @Sendable () -> [SensorKitCollectionSource]
        var stop: Stop

        @MainActor
        func unpermitted(retaining snapshot: ParticipantCollectionSnapshot?) throws -> [SensorKitCollectionSource] {
            // Recording follows ongoing enrollments. An ended one only keeps what was recorded before its end.
            let ongoing = try snapshot?.ongoing()
            return configured().filter { source in ongoing.map { source.isPermitted(by: $0) } != true }
        }

        @MainActor
        func stopUnpermitted(
            retaining snapshot: ParticipantCollectionSnapshot? = nil,
            checkSession: @MainActor @Sendable () throws -> Void
        ) async throws {
            if let failure = try await attemptStops(unpermitted(retaining: snapshot), checkSession: checkSession) {
                throw failure
            }
        }

        @MainActor
        func attemptStops(
            _ sensors: [SensorKitCollectionSource], checkSession: @MainActor @Sendable () throws -> Void
        ) async throws -> (any Error)? {
            try checkSession()
            var failure: (any Error)?
            for source in sensors {
                do { try await stop(source, checkSession) } catch {
                    try checkSession()
                    if error is CancellationError { throw error }
                    failure = failure ?? error
                    continue
                }
                try checkSession()
            }
            return failure
        }
    }

    static var sources: [SensorKitCollectionSource] { sources(in: .main) }

    static func sources(in bundle: Bundle) -> [SensorKitCollectionSource] {
        guard GroveSensorKit.SensorKit.isAvailable else {
            return []
        }
        return selectedSources(
            enabled: bundle.object(forInfoDictionaryKey: "TroveSensorKitEnabled") as? String,
            privacyPolicyURL: bundle.object(forInfoDictionaryKey: "NSSensorKitPrivacyPolicyURL") as? String,
            identifiers: bundle.object(forInfoDictionaryKey: "TroveSensorKitSources") as? [String] ?? []
        ).filter { $0.sensor != nil }
    }

    static func selectedSources(enabled: String?, privacyPolicyURL: String?, identifiers: [String]) -> [SensorKitCollectionSource] {
        guard enabled == "YES", let privacyPolicyURL,
              let url = URL(string: privacyPolicyURL), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, !privacyPolicyURL.contains("$(") else {
            return []
        }
        let sources = identifiers.compactMap(SensorKitCollectionSource.init(rawValue:))
        guard sources.count == identifiers.count, Set(sources).count == sources.count else {
            return []
        }
        return sources
    }

    @MainActor
    static func stopRecording(
        configured: [SensorKitCollectionSource] = sources,
        retaining selected: [SensorKitCollectionSource] = [],
        sourceRevoked: Bool = false,
        checkSession: @MainActor @Sendable () throws -> Void = { try Task.checkCancellation() },
        stop: @escaping Stop = Recording.system.stop
    ) async throws {
        let targets = configured.filter { sourceRevoked || !selected.contains($0) }
        let recording = Recording(configured: { [] }, stop: stop)
        if let failure = try await recording.attemptStops(targets, checkSession: checkSession) {
            throw failure
        }
    }

    @MainActor
    private static func stopAuthorizedSensor(
        _ source: SensorKitCollectionSource, checkSession: @MainActor @Sendable () throws -> Void
    ) async throws {
        if let sensor = source.sensor, sensor.authorizationStatus == .authorized {
            try await sensor.stopRecording(checking: checkSession)
        }
    }
}
