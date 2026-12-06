//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import Foundation
import GroveFHIRContract
import GroveHealthKitFHIR
import HealthKit
import ModelsR4
import TroveAPIClient


extension HealthKitAcquisition {
    struct PreparedPage {
        let payloads: [EventDeliveryJournal.Payload]
        let recordingDeclarations: [[Components.Schemas.RecordingTransferDeclaration]]
        var omissions: [OmissionDraft] = []
    }

    struct InputRecords {
        var records: [HealthKitFHIRExporter.Record] = []
        var recordings: [UUID: HealthKitRecordingFile] = [:]
        #if !os(watchOS)
        var clinicalRecords: [UUID: ClinicalRecordFiles] = [:]
        #endif
        var companions: Set<UUID> = []
    }

    struct ConversionTiming {
        let batchInstant: Date
        let records: [UUID: Date]
        let deletions: [UUID: Date]
    }

    /// The application's build identifies its converter code. Bump the policy marker when export
    /// options change; application and host facts also affect the conversion Provenance.
    static func conversionConfiguration(application: ApplicationDevice, host: HostDevice) throws -> Data {
        try JSONEncoder().encode([
            "trove-healthkit-record-v4-source-document-dates", application.name, application.bundleIdentifier,
            application.version, application.build, host.operatingSystemName, host.operatingSystemVersion,
            host.operatingSystemBuild, host.productType, host.model, host.name, host.manufacturer
        ])
    }

    /// Source revision is assigned by the HealthKit store and can differ from an unsaved object's
    /// revision. Include it so changed writer facts receive a new conversion time.
    static func recordConfiguration(for sample: HKSample, converter: Data) throws -> Data {
        let writer = try JSONEncoder().encode(writerFacts(of: sample))
        return try JSONEncoder().encode([converter, writer])
    }

    /// An object that was never saved has no source revision, although the imported property is not optional.
    /// Read it dynamically and state no writer facts for it; reading the missing revision yields undefined values.
    private static func writerFacts(of sample: HKSample) -> [String?] {
        guard let revision = sample.value(forKey: "sourceRevision") as? HKSourceRevision else {
            return []
        }
        return [
            revision.source.name, revision.source.bundleIdentifier, revision.version, revision.productType,
            String(revision.operatingSystemVersion.majorVersion), String(revision.operatingSystemVersion.minorVersion),
            String(revision.operatingSystemVersion.patchVersion)
        ]
    }

    static func exporter(
        source: Components.Schemas.ParticipantSource,
        privacy: OpaqueIdentityScope,
        application: ApplicationDevice,
        host: HostDevice,
        stream: HealthKitQueryDefinition.Stream = .heartRate
    ) throws -> HealthKitFHIRExporter {
        let participant = try BusinessIdentifier(
            system: IdentifierSystem(source.participantIdentifier.system), value: source.participantIdentifier.value
        )
        let producer = try ExchangeProducer(
            identityScope: privacy, subject: .logical(participant), application: application, host: host
        )
        var options = HealthKitFHIRExporter.Options()
        options.route = stream == .workoutRoute ? .authorized : .omit
        options.nativeIdentifier = .authorized(system: try source.nativeRecordIdentifierSystem())
        options.syncIdentifier = .authorized
        // Trove preserves all source metadata, identifying and custom keys included; no study narrows it.
        options.metadata = .all
        return try HealthKitFHIRExporter(
            producer: producer,
            repositoryScope: BusinessIdentifier(
                system: IdentifierSystem(source.repositoryScope.system), value: source.repositoryScope.value
            ),
            options: options
        )
    }

    static func prepare(
        _ delta: Delta,
        exporter: HealthKitFHIRExporter,
        snapshot: ParticipantCollectionSnapshot,
        timing: ConversionTiming,
        profile: CollectionObservationProfile = .heartRate
    ) async throws -> PreparedPage {
        try await prepare(delta, exporter: exporter, snapshot: snapshot, timing: timing, stream: .init(profile))
    }

    static func prepare(
        _ delta: Delta,
        exporter: HealthKitFHIRExporter,
        snapshot: ParticipantCollectionSnapshot,
        timing: ConversionTiming,
        stream: HealthKitQueryDefinition.Stream
    ) async throws -> PreparedPage {
        guard Set(delta.added.map(\.uuid)).count == delta.added.count else { throw AcquisitionError.unsupportedDelta }
        if stream.profile == .food {
            return try await prepareFood(delta, exporter: exporter, snapshot: snapshot, timing: timing, stream: stream)
        }
        var nativeConsents: [UUID: Set<UUID>] = [:]
        let samples = try delta.added.filter { sample in
            let consents = try Set(consentIDs(for: sample, stream: stream, snapshot: snapshot))
            nativeConsents[sample.uuid] = consents
            return !consents.isEmpty
        }
        var payloads: [EventDeliveryJournal.Payload] = []
        var declarations: [[Components.Schemas.RecordingTransferDeclaration]] = []
        var omissions: [OmissionDraft] = []
        let samplesByID = Dictionary(samples.map { ($0.uuid, $0) }) { first, _ in first }
        let groups = try Dictionary(grouping: samples) { sample in
            guard let instant = timing.records[sample.uuid] else { throw AcquisitionError.unsupportedDelta }
            return instant
        }
        for time in groups.keys.sorted() {
            let input = try await inputRecords(groups[time] ?? [], stream: stream, delta: delta)
            try await exporter.export(records: input.records, at: time) { result in
                guard !input.companions.contains(result.source.uuid) else {
                    return
                }
                guard let consents = nativeConsents[result.source.uuid], let sample = samplesByID[result.source.uuid] else {
                    throw AcquisitionError.unsupportedDelta
                }
                let outcome = try Self.preparedOutcome(
                    result,
                    sample: sample,
                    stream: stream,
                    snapshot: snapshot,
                    consents: consents,
                    input: input.documentInput(for: result.source.uuid)
                )
                payloads += outcome.payloads
                declarations += outcome.recordingDeclarations
                omissions += outcome.omissions
            }
        }
        let deletions = try retractions(delta, timing: timing, stream: stream)
        try await exporter.retract(deletions, at: timing.batchInstant) { result in
            guard case .record(let record) = result.outcome else { throw AcquisitionError.unsupportedDelta }
            payloads.append(.init(bytes: record.json, targets: []))
            declarations.append([])
        }
        guard omissions.count <= maximumPageOutputs else { throw EventDeliveryJournal.JournalError.capacityExceeded }
        return PreparedPage(payloads: payloads, recordingDeclarations: declarations, omissions: omissions)
    }

    /// The page contribution of one export: a refusal becomes an omission where the stream allows one,
    /// and a collected record becomes a payload with an omission for the fields the converter left out.
    static func preparedOutcome(
        _ result: HealthKitFHIRExporter.Export,
        sample: HKSample,
        stream: HealthKitQueryDefinition.Stream,
        snapshot: ParticipantCollectionSnapshot,
        consents: Set<UUID>,
        input: DocumentRead? = nil
    ) throws -> PreparedPage {
        switch result.outcome {
        case .refused(let error):
            guard let omission = try refusalOmission(error, sample: sample, stream: stream, consents: consents) else {
                throw AcquisitionError.unsupportedDelta
            }
            return PreparedPage(payloads: [], recordingDeclarations: [], omissions: [omission])
        case .record(let record):
            guard let prepared = try payload(for: record, stream: stream, snapshot: snapshot, nativeConsents: consents, input: input) else {
                return PreparedPage(payloads: [], recordingDeclarations: [])
            }
            let targeted = Set(prepared.payload.targets.map(\.consentID))
            let omission = try fieldOmission(
                result.warnings, sample: sample, stream: stream, consents: targeted, omittedFiles: input?.omittedFiles ?? []
            )
            return PreparedPage(
                payloads: [prepared.payload],
                recordingDeclarations: [prepared.declarations],
                omissions: omission.map { [$0] } ?? []
            )
        }
    }

    /// The exporter records of consented samples, their recording files, and the independent companions an ECG names:
    /// its symptoms are separate records that only their own consented streams collect.
    private static func inputRecords(_ samples: [HKSample], stream: HealthKitQueryDefinition.Stream, delta: Delta) async throws -> InputRecords {
        var input = InputRecords()
        for sample in samples {
            if stream.timeBasis != .measurementTime {
                switch try await delta.readDocument(sample) {
                case .file(let recording):
                    input.recordings[sample.uuid] = recording
                    input.records.append(.fileRecording(recording))
                #if !os(watchOS)
                case .clinicalRecord(let files):
                    guard files.record.uuid == sample.uuid else { throw AcquisitionError.unsupportedDelta }
                    input.clinicalRecords[sample.uuid] = files
                    input.records.append(files.exportRecord)
                #endif
                }
                continue
            }
            let record = try await inputRecord(sample, stream: stream, delta: delta)
            switch record {
            case .fileRecording(let recording): input.recordings[sample.uuid] = recording
            case .electrocardiogram(_, _, .samples(let symptoms)): input.companions.formUnion(symptoms.map(\.uuid))
            default: break
            }
            input.records.append(record)
        }
        return input
    }

    private static func inputRecord(
        _ sample: HKSample, stream: HealthKitQueryDefinition.Stream, delta: Delta
    ) async throws -> HealthKitFHIRExporter.Record {
        if stream.profile == .healthKitRecording {
            guard let series = sample as? HKHeartbeatSeriesSample else { throw AcquisitionError.unsupportedDelta }
            return .fileRecording(try await delta.readHeartbeatSeries(series))
        }
        if stream.profile == .electrocardiogram {
            guard let ecg = sample as? HKElectrocardiogram else { throw AcquisitionError.unsupportedDelta }
            let record = try await delta.readElectrocardiogram(ecg)
            guard case .electrocardiogram(let read, _, _) = record, read.uuid == ecg.uuid else { throw AcquisitionError.unsupportedDelta }
            return record
        }
        guard stream == .workoutRoute else {
            return .sample(sample)
        }
        guard let route = sample as? HKWorkoutRoute else { throw AcquisitionError.unsupportedDelta }
        // Read companion locations only after the native interval has an accepted route consent.
        return .fileRecording(try await delta.readRoute(route))
    }

    static func retractions(
        _ delta: Delta, timing: ConversionTiming, stream: HealthKitQueryDefinition.Stream
    ) throws -> [HealthKitFHIRExporter.Deletion] {
        guard let type = HealthKitSourceType(rawValue: try sampleType(for: stream).identifier) else { throw AcquisitionError.unsupportedDelta }
        return try delta.deletedIDs.map { id in
            guard let detectedAt = timing.deletions[id] else { throw AcquisitionError.unsupportedDelta }
            return .init(uuid: id, sourceType: type, deletedAfter: nil, detectedAt: detectedAt)
        }
    }

    static func consentIDs(
        for sample: HKSample, profile: CollectionObservationProfile, snapshot: ParticipantCollectionSnapshot
    ) throws -> [UUID] {
        try consentIDs(for: sample, stream: .init(profile), snapshot: snapshot)
    }

    static func consentIDs(
        for sample: HKSample, stream: HealthKitQueryDefinition.Stream, snapshot: ParticipantCollectionSnapshot
    ) throws -> [UUID] {
        guard sample.sampleType == (try sampleType(for: stream)) else { throw AcquisitionError.unsupportedDelta }
        return try snapshot.consentIDs(
            profile: stream.profile,
            start: sample.startDate,
            end: stream.profile.permitsEffectiveTime(hasEnd: true) ? sample.endDate : nil,
            requiresWorkoutRoute: stream == .workoutRoute,
            sourceTypeIdentifier: stream.sourceTypeIdentifier,
            timeBasis: stream.timeBasis
        )
    }

    private static func primaryObservation(
        _ observations: [(BundleEntry, Observation)], profile: CollectionObservationProfile
    ) throws -> Observation {
        let primary = observations.filter { $0.1.meta?.profile?.contains(where: { $0.value?.url.absoluteString == profile.rawValue }) == true }
        guard primary.count == 1, let (_, observation) = primary.first else { throw AcquisitionError.unsupportedDelta }
        let fullURLs = observations.compactMap { $0.0.fullUrl?.value?.url.absoluteString }
        guard fullURLs.count == observations.count, Set(fullURLs).count == fullURLs.count else { throw AcquisitionError.unsupportedDelta }
        if profile == .workout {
            let segments = observations.filter { $0.1.meta?.profile?.contains(Profile.groveMobileWorkoutSegment) == true }
            let members = observation.hasMember?.compactMap { $0.reference?.value?.string } ?? []
            guard segments.count + 1 == observations.count, members.count == segments.count,
                  Set(members) == Set(segments.compactMap { $0.0.fullUrl?.value?.url.absoluteString }) else {
                throw AcquisitionError.unsupportedDelta
            }
        } else if profile == .electrocardiogram {
            // The average heart rate is derived from the waveform and is selected with it.
            let derived = observations.filter { $0.1.meta?.profile?.contains(Profile.healthkitEcgAverageHeartRateObservation) == true }
            guard derived.count <= 1, derived.count + 1 == observations.count else { throw AcquisitionError.unsupportedDelta }
        } else {
            guard observations.count == 1 else { throw AcquisitionError.unsupportedDelta }
        }
        return observation
    }

    static func payload(
        for record: ExchangeRecord,
        stream: HealthKitQueryDefinition.Stream,
        snapshot: ParticipantCollectionSnapshot,
        nativeConsents: Set<UUID>,
        input: DocumentRead?
    ) throws -> (payload: EventDeliveryJournal.Payload, declarations: [Components.Schemas.RecordingTransferDeclaration])? {
        if stream == .workoutRoute || stream.profile.isDocument {
            return try filePayload(for: record, stream: stream, snapshot: snapshot, nativeConsents: nativeConsents, input: input)
        }
        guard record.json.count <= EventSubmissionLimits.maximumEventBytes else { throw EventDeliveryJournal.JournalError.capacityExceeded }
        let profile = stream.profile
        let graph = try ExchangeGraph(validating: record.json, kind: .active)
        let observations = (graph.bundle.entry ?? []).compactMap { entry in
            if case .observation(let observation)? = entry.resource { (entry, observation) } else { nil }
        }
        let observation = try primaryObservation(observations, profile: profile)
        let fullURLs = observations.compactMap { $0.0.fullUrl?.value?.url.absoluteString }
        // Native and canonical wire timestamps must both be covered. Rounding must
        // never move a sample across an accepted measurement boundary.
        let wireConsents: [UUID]
        switch observation.effective {
        case .dateTime(let effective):
            guard let date = effective.value else { throw AcquisitionError.unsupportedDelta }
            wireConsents = try snapshot.consentIDs(
                profile: profile, start: date.asNSDate(), end: nil, sourceTypeIdentifier: stream.sourceTypeIdentifier
            )
        case .period(let period):
            guard let start = period.start?.value, let end = period.end?.value else { throw AcquisitionError.unsupportedDelta }
            wireConsents = try snapshot.consentIDs(
                profile: profile, start: start.asNSDate(), end: end.asNSDate(), sourceTypeIdentifier: stream.sourceTypeIdentifier
            )
        default:
            throw AcquisitionError.unsupportedDelta
        }
        let consents = wireConsents.filter { nativeConsents.contains($0) }
        guard !consents.isEmpty else {
            return nil
        }
        return (.init(bytes: record.json, targets: consents.map { .init(consentID: $0, outputFullURLs: fullURLs) }), [])
    }
}


extension HealthKitAcquisition {
    func preparePage(
        _ delta: Delta,
        checkpoint: EventDeliveryJournal.Checkpoint,
        snapshot: ParticipantCollectionSnapshot,
        exporter: HealthKitFHIRExporter,
        configuration: Data
    ) async throws -> PreparedPage {
        let definition = try HealthKitQueryDefinition(bytes: checkpoint.queryDefinition)
        let selected = try Self.partition(delta, definition: definition)
        let eligible = try selected.added.filter {
            try !Self.consentIDs(for: $0, stream: definition.stream, snapshot: snapshot).isEmpty
        }
        let instant = try await journal.conversionInstant(from: checkpoint)
        let detections = try await journal.deletionDetections(for: delta.deletedIDs, from: checkpoint, at: instant)
        var records: [UUID: Date] = [:]
        let conversionSamples = try Self.conversionSamples(eligible, stream: definition.stream, snapshot: snapshot)
        let groups = try Dictionary(grouping: conversionSamples) { try Self.recordConfiguration(for: $0, converter: configuration) }
        for (context, samples) in groups {
            let saved = try await journal.healthKitConversionInstants(
                for: samples.map(\.uuid), configuration: context, from: checkpoint, at: instant
            )
            records.merge(saved) { first, _ in first }
        }
        return try await Self.prepare(
            selected,
            exporter: exporter,
            snapshot: snapshot,
            timing: ConversionTiming(batchInstant: instant, records: records, deletions: detections),
            stream: definition.stream
        )
    }
}


extension HealthKitAcquisition {
    /// The payload of a record whose bytes travel as uploaded recordings: one file, or a clinical record's files.
    private static func filePayload(
        for record: ExchangeRecord,
        stream: HealthKitQueryDefinition.Stream,
        snapshot: ParticipantCollectionSnapshot,
        nativeConsents: Set<UUID>,
        input: DocumentRead?
    ) throws -> (payload: EventDeliveryJournal.Payload, declarations: [Components.Schemas.RecordingTransferDeclaration])? {
        #if !os(watchOS)
        if case .clinicalRecord(let files) = input {
            return try clinicalRecordPayload(for: record, files: files, stream: stream, snapshot: snapshot, nativeConsents: nativeConsents)
        }
        #endif
        guard case .file(let recording) = input else { throw AcquisitionError.unsupportedDelta }
        return try recordingPayload(for: record, recording: recording, stream: stream, snapshot: snapshot, nativeConsents: nativeConsents).map {
            ($0.payload, [$0.declaration])
        }
    }
}


extension HealthKitAcquisition.InputRecords {
    /// The staged bytes the exporter's record of `sample` carries, if any.
    func documentInput(for sample: UUID) -> HealthKitAcquisition.DocumentRead? {
        #if !os(watchOS)
        if let files = clinicalRecords[sample] {
            return .clinicalRecord(files)
        }
        #endif
        return recordings[sample].map { .file($0) }
    }
}


extension HealthKitAcquisition.DocumentRead {
    /// The files of a clinical record that Trove could not carry, each with its reason.
    var omittedFiles: [CollectionOmission.Reason] {
        #if !os(watchOS)
        if case .clinicalRecord(let files) = self {
            return files.omissions
        }
        #endif
        return []
    }
}

#endif
