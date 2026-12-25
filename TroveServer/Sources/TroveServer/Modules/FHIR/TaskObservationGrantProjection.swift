// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Projects only the receipt worker's validated record, before acquiring custody locks.
struct TaskObservationGrantProjection: Sendable {
    let prepared: TaskObservationPreparation.Prepared
    let event: ValidatedExchangeEvent
    let outputURLs: Set<String>

    init(_ prepared: TaskObservationPreparation.Prepared) throws {
        let record = prepared.event.record
        let event = try FHIRPointProjection.project(receipt: prepared.event)
        let receipt = prepared.receipt.receipt
        let admission = prepared.receipt.admission
        let authored = try ClinicalMeasurementBounds(sourceStart: receipt.authored)
        guard try authored.includes(
            windowStart: max(admission.window.start, admission.startedAt.flooredToSecond),
            windowEnd: admission.window.end,
            asOf: receipt.acceptedAt
        ) else { throw FHIRValidationClient.invalid }
        self.outputURLs = try Self.completeOutputs(event.collectionOutputs, expected: record.outputFullURLs, authored: authored)
        self.prepared = prepared
        self.event = event
    }

    /// Only a session started before the enrollment end, with its receipt accepted before the study closed, can drain later.
    static func requireAcceptance(
        at acceptedAt: Date, sessionStart: Date, lifecycle: StudyLifecycle, enrollmentEnd: Date?
    ) throws {
        guard lifecycle.archivedAt == nil else { throw ServerError.forbidden }
        guard lifecycle.dataCollectionClosedAt.map({ acceptedAt < $0 }) ?? true else {
            throw StudyLifecycle.dataCollectionClosed
        }
        guard enrollmentEnd.map({ sessionStart < $0 }) ?? true else { throw ServerError.forbidden }
    }

    /// Profile admission belongs to preparation and point projection. Here every output must carry the exact authored instant.
    static func completeOutputs(
        _ outputs: [ClinicalGrantStore.Output], expected: [String], authored: ClinicalMeasurementBounds
    ) throws -> Set<String> {
        let urls = Set(outputs.map(\.fullURL))
        guard authored.end == nil, !urls.isEmpty, urls.count == outputs.count,
              urls.count == expected.count, urls == Set(expected),
              outputs.allSatisfy({ output in
                  !output.profile.isEmpty && output.measurementBounds == authored
                      && output.sourceTypeIdentifier == nil && output.rowExtent == nil
              }) else { throw FHIRValidationClient.invalid }
        return urls
    }
}
