//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import CoreLocation
import Foundation
import GroveFHIRContract
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit
import TroveAPIClient


/// The locations of one route, read from HealthKit only when the recording writer requests the next one.
private struct RouteLocations: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol {
        var locations: HKWorkoutRouteQueryDescriptor.Results.AsyncIterator

        mutating func next() async throws -> CLLocation? {
            try await locations.next()
        }
    }

    let route: HKWorkoutRoute
    let healthStore: HKHealthStore

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(locations: HKWorkoutRouteQueryDescriptor(route).results(for: healthStore).makeAsyncIterator())
    }
}


extension HealthKitAcquisition {
    /// After the last accepted window ended, a deletion can concern a sample no study ever received.
    /// Only records this device prepared are retracted then. The raw change count still drains every page.
    func knownDeletions(
        in delta: Delta,
        stream: HealthKitQueryDefinition.Stream,
        checkpoint: EventDeliveryJournal.Checkpoint,
        snapshot: ParticipantCollectionSnapshot
    ) async throws -> Delta {
        guard !delta.deletedIDs.isEmpty, let end = snapshot.measurementEnd(of: stream), end <= .now else {
            return delta
        }
        return try await delta.retracting(journal.previouslyConvertedHealthKitRecords(delta.deletedIDs, from: checkpoint))
    }

    func catchUp(
        localID: UUID,
        application: ApplicationDevice,
        host: HostDevice,
        streams: Set<HealthKitQueryDefinition.Stream> = Set(HealthKitQueryDefinition.Stream.allCases),
        reviewDocuments: Bool = false,
        includingRecentlyRead: Bool = false,
        at now: Date = .now,
        query: @Sendable (HealthKitQueryDefinition, QueryAnchor) async throws -> Delta
    ) async throws -> Progress {
        let (sourceID, state) = try await passAuthority(localID: localID, reviewDocuments: reviewDocuments)
        var plan = try await journal.healthKitQueryPlan(for: sourceID, state: state, at: now)
        let build = "\(application.version)/\(application.build ?? "")"
        // A participant's own document review always reads.
        let ended = reviewDocuments ? [] : Self.endedStreams(streams, in: state, at: now)
        let skipped = includingRecentlyRead ? [] : try await recentlyRead(ended, plan: plan, build: build, at: now)
        let dueStreams = streams.subtracting(skipped)
        let isSelected = { (query: HealthKitQueryPlan.Query) in
            (query.definition.stream.timeBasis == .cdaSourceDocumentPeriod) == reviewDocuments
                && dueStreams.contains(query.definition.stream)
        }
        // With many streams, live queries leave half of the pass to history.
        var liveIDs = plan.liveQueries
            .filter(isSelected)
            .prefix(4)
            .map { $0.checkpoint.queryID }
        // A stream that fails ends only its own queries; its first failure is reported after the others were read.
        var failed: Set<HealthKitQueryDefinition.Stream> = []
        var failure: (any Error)?
        var pages = 0
        while pages < 8 {
            try await checkSession()
            let nextLive = liveIDs.isEmpty ? nil : liveIDs.removeFirst()
            let selected = nextLive.flatMap { id in plan.queries.first { $0.checkpoint.queryID == id } }
                ?? plan.pendingQueries.first { isSelected($0) && !failed.contains($0.definition.stream) }
            guard let selected else { break }
            do {
                _ = try await collect(
                    localID: localID,
                    application: application,
                    host: host,
                    selection: Selection(queryID: selected.checkpoint.queryID, state: state),
                    query: query
                )
                pages += 1
            } catch where Self.endsOnlyItsStream(error) {
                try await checkSession()
                failed.insert(selected.definition.stream)
                failure = failure ?? error
            }
            plan = try await journal.healthKitQueryPlan(for: sourceID, state: state, at: now)
        }
        try await checkSession()
        let finished = try await journal.finishHealthKitQuerySweep(
            plan, state: state, streams: dueStreams.subtracting(failed), reviewDocuments: reviewDocuments
        )
        if finished {
            for stream in ended.subtracting(skipped).subtracting(failed) {
                try await journal.recordEndedStreamRead(stream.rawValue, sourceID: sourceID, application: build, at: now)
            }
        }
        if let failure { throw failure }
        return finished ? .caughtUp : .needsAnotherPass
    }

    private func passAuthority(localID: UUID, reviewDocuments: Bool) async throws -> (sourceID: UUID, state: ParticipantCollectionState) {
        try await checkSession()
        let setup = try await journal.sourceSetup(for: localID)
        guard let binding = setup.binding, !binding.isRevoked, let sourceID = UUID(uuidString: binding.source.id) else {
            throw EventDeliveryJournal.JournalError.sourceRevoked
        }
        let state = try await journal.collectionState()
        if reviewDocuments {
            guard state.snapshot?.permitsDocumentReview == true else {
                throw ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized
            }
        }
        return (sourceID, state)
    }

    /// The ended streams that were read to their end within the last day by this build.
    private func recentlyRead(
        _ ended: Set<HealthKitQueryDefinition.Stream>, plan: HealthKitQueryPlan, build: String, at now: Date
    ) async throws -> Set<HealthKitQueryDefinition.Stream> {
        var result: Set<HealthKitQueryDefinition.Stream> = []
        for stream in ended where !plan.hasUnfinishedQuery(for: stream) {
            if try await !journal.isEndedStreamDue(stream.rawValue, sourceID: plan.sourceID, application: build, at: now) {
                result.insert(stream)
            }
        }
        return result
    }
}


extension HealthKitAcquisition {
    /// Cancellation, a closed session, and a full, changed or damaged journal end the whole pass.
    private static func endsOnlyItsStream(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError, AcquisitionError.authenticationRequired, is ParticipantCollectionSnapshot.CollectionError: false
        case let error as EventDeliveryJournal.JournalError: error == .recordTooLarge
        default: true
        }
    }

    private static func endedStreams(
        _ streams: Set<HealthKitQueryDefinition.Stream>, in state: ParticipantCollectionState, at now: Date
    ) -> Set<HealthKitQueryDefinition.Stream> {
        streams.filter { stream in
            guard stream.timeBasis != .cdaSourceDocumentPeriod, let end = state.snapshot?.measurementEnd(of: stream) else {
                return false
            }
            return end <= now
        }
    }

    static func query(
        _ healthKit: GroveHealthKit.HealthKit,
        definition: HealthKitQueryDefinition,
        anchor previous: QueryAnchor,
        maximumRecordingBytes: Int,
        reviewDocuments: Bool = false
    ) async throws -> Delta {
        var anchor = previous
        let options: HKQueryOptions = definition.usesOverlapPredicate ? [] : [.strictStartDate]
        let predicate = HKQuery.predicateForSamples(withStart: definition.start, end: definition.end, options: options)
        if definition.stream.timeBasis != .measurementTime {
            guard reviewDocuments || definition.stream.timeBasis != .cdaSourceDocumentPeriod else {
                throw AcquisitionError.documentReviewRequired
            }
            return try await queryDocument(
                healthKit, stream: definition.stream, anchor: anchor, predicate: predicate, maximumRecordingBytes: maximumRecordingBytes
            )
        }
        switch definition.stream {
        case .workout:
            let changes = try await healthKit.query(.workout, timeRange: .ever, anchor: &anchor, limit: 64, predicate: predicate)
            return Delta(added: changes.added, deletedIDs: changes.deleted.map(\.uuid), nextAnchor: anchor)
        case .workoutRoute:
            let changes = try await healthKit.query(.workoutRoute, timeRange: .ever, anchor: &anchor, limit: 1, predicate: predicate)
            return Delta(added: changes.added, deletedIDs: changes.deleted.map(\.uuid), nextAnchor: anchor, readRoute: { route in
                try await HealthKitRecordingFile.workoutRoute(
                    route,
                    locations: RouteLocations(route: route, healthStore: healthKit.healthStore),
                    relativePath: "recordings/\(route.uuid.uuidString.lowercased()).csv",
                    maximumByteCount: maximumRecordingBytes
                )
            })
        case .sleepStage:
            let changes = try await healthKit.query(.sleepAnalysis, timeRange: .ever, anchor: &anchor, limit: 64, predicate: predicate)
            return Delta(added: changes.added, deletedIDs: changes.deleted.map(\.uuid), nextAnchor: anchor)
        default:
            if definition.stream.profile == .healthKitRecording {
                return try await queryHeartbeats(healthKit, anchor: &anchor, predicate: predicate, maximumRecordingBytes: maximumRecordingBytes)
            }
            return try await queryObservation(healthKit, stream: definition.stream, anchor: &anchor, predicate: predicate)
        }
    }

    static func partition(_ delta: Delta, definition: HealthKitQueryDefinition) throws -> Delta {
        let expectedType = try sampleType(for: definition.stream)
        guard Set(delta.added.map(\.uuid)).count == delta.added.count,
              delta.added.allSatisfy({ $0.sampleType == expectedType && $0.startDate.timeIntervalSince1970.isFinite
                  && $0.endDate.timeIntervalSince1970.isFinite && $0.endDate >= $0.startDate }) else {
            throw AcquisitionError.unsupportedDelta
        }
        return Delta(
            added: delta.added.filter { definition.contains($0.startDate, ending: definition.usesOverlapPredicate ? $0.endDate : nil) },
            deletedIDs: delta.deletedIDs,
            nextAnchor: delta.nextAnchor,
            readHeartbeatSeries: delta.readHeartbeatSeries,
            readDocument: delta.readDocument,
            readRoute: delta.readRoute,
            readElectrocardiogram: delta.readElectrocardiogram
        )
    }

    /// HealthKit read type for a supported collection measurement.
    public static func sampleType(for profile: CollectionObservationProfile) throws -> HKSampleType {
        try sampleType(for: HealthKitQueryDefinition.Stream(profile))
    }

    /// HealthKit read type for each independently anchored stream.
    public static func sampleType(for stream: HealthKitQueryDefinition.Stream) throws -> HKSampleType {
        if stream.timeBasis != .measurementTime {
            return try documentType(for: stream)
        }
        return switch stream {
        case .sleepStage: HKCategoryType(.sleepAnalysis)
        case .workout: HKSampleType.workoutType()
        case .workoutRoute: HKSeriesType.workoutRoute()
        default: try observationType(for: stream)
        }
    }

    private static func observationType(for stream: HealthKitQueryDefinition.Stream) throws -> HKSampleType {
        switch stream.profile {
        case .food: SampleType.food.hkSampleType
        case .bloodPressure: SampleType.bloodPressure.hkSampleType
        case .stateOfMind: SampleType.stateOfMind.hkSampleType
        case .gad7: SampleType.gad7.hkSampleType
        case .phq9: SampleType.phq9.hkSampleType
        case .audiogram: SampleType.audiogram.hkSampleType
        case .electrocardiogram: SampleType.electrocardiogram.hkSampleType
        case .healthKitRecording: SampleType.heartbeatSeries.hkSampleType
        default:
            if stream.profile.categorySource != nil {
                try categoryType(for: stream).hkSampleType
            } else {
                try quantityType(for: stream).hkSampleType
            }
        }
    }

    private static func queryObservation(
        _ healthKit: GroveHealthKit.HealthKit, stream: HealthKitQueryDefinition.Stream, anchor: inout QueryAnchor, predicate: NSPredicate
    ) async throws -> Delta {
        switch stream.profile {
        case .food: try await queryFood(healthKit, anchor: &anchor, predicate: predicate)
        case .bloodPressure: try await querySamples(.bloodPressure, healthKit: healthKit, anchor: &anchor, predicate: predicate)
        case .stateOfMind: try await querySamples(.stateOfMind, healthKit: healthKit, anchor: &anchor, predicate: predicate)
        case .gad7: try await querySamples(.gad7, healthKit: healthKit, anchor: &anchor, predicate: predicate)
        case .phq9: try await querySamples(.phq9, healthKit: healthKit, anchor: &anchor, predicate: predicate)
        case .audiogram: try await querySamples(.audiogram, healthKit: healthKit, anchor: &anchor, predicate: predicate)
        case .electrocardiogram: try await queryElectrocardiograms(healthKit, anchor: &anchor, predicate: predicate)
        default:
            if stream.profile.categorySource != nil {
                try await querySamples(categoryType(for: stream), healthKit: healthKit, anchor: &anchor, predicate: predicate)
            } else {
                try await querySamples(quantityType(for: stream), healthKit: healthKit, anchor: &anchor, predicate: predicate)
            }
        }
    }

    private static func querySamples<Sample>(
        _ type: SampleType<Sample>, healthKit: GroveHealthKit.HealthKit, anchor: inout QueryAnchor, predicate: NSPredicate
    ) async throws -> Delta {
        let changes = try await healthKit.query(type, timeRange: .ever, anchor: &anchor, limit: 64, predicate: predicate)
        return Delta(added: changes.added, deletedIDs: changes.deleted.map(\.uuid), nextAnchor: anchor)
    }

    static func categoryType(for stream: HealthKitQueryDefinition.Stream) throws -> SampleType<HKCategorySample> {
        guard let source = stream.profile.nativeSources.first(where: { $0.sourceTypeIdentifier == stream.sourceTypeIdentifier }),
              HealthKitSourceType(rawValue: source.sourceTypeIdentifier) != nil,
              let type = SampleType<HKCategorySample>(HKCategoryTypeIdentifier(rawValue: source.sourceTypeIdentifier)) else {
            throw AcquisitionError.unsupportedDelta
        }
        return type
    }

    /// Reuse Grove's typed SDK lookup; guide membership alone never manufactures an unavailable type.
    static func quantityType(for stream: HealthKitQueryDefinition.Stream) throws -> SampleType<HKQuantitySample> {
        guard let source = stream.profile.nativeSources.first(where: { $0.sourceTypeIdentifier == stream.sourceTypeIdentifier }),
              HealthKitSourceType(rawValue: source.sourceTypeIdentifier) != nil,
              let type = SampleType<HKQuantitySample>(HKQuantityTypeIdentifier(rawValue: source.sourceTypeIdentifier)) else {
            throw AcquisitionError.unsupportedDelta
        }
        return type
    }
}

#endif
