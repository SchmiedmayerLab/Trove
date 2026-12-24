// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct TaskObservationGrantProjectionTests {
    enum InvalidOutput: CaseIterable {
        case empty, missing, extra, duplicate, wrongURL, unprofiled, interval, afterAuthored, beforeAuthored, adapterEvidence
    }

    private static let authored = "2026-08-28T08:32:00.1234567-07:00"
    private static let profiles = [
        "https://example.org/fhir/StructureDefinition/catalog-quantity",
        "https://example.org/fhir/StructureDefinition/catalog-panel"
    ]
    private static let urls = [
        "urn:uuid:9a88fc35-b203-4905-8660-511277427770",
        "urn:uuid:53e7f026-b018-485b-aced-d7afed118914"
    ]

    private static func outputs(at bounds: ClinicalMeasurementBounds) -> [ClinicalGrantStore.Output] {
        zip(urls, profiles).map { .init(fullURL: $0, profile: $1, measurementBounds: bounds) }
    }

    @Test
    func keepsEveryValidatedOutputAtTheExactAuthoredInstant() throws {
        let authored = try ClinicalMeasurementBounds(sourceStart: Self.authored)
        let equivalent = try ClinicalMeasurementBounds(sourceStart: "2026-08-28T15:32:00.123456700Z")
        let covered = try TaskObservationGrantProjection.completeOutputs(
            Self.outputs(at: equivalent), expected: Self.urls, authored: authored
        )
        #expect(covered == Set(Self.urls))
    }

    @Test(arguments: InvalidOutput.allCases)
    func refusesTheWholeOutputSetForAnInvalidPoint(_ change: InvalidOutput) throws {
        let authored = try ClinicalMeasurementBounds(sourceStart: Self.authored)
        var outputs = Self.outputs(at: authored)
        var expected = Self.urls
        switch change {
        case .empty:
            outputs = []
            expected = []
        case .missing:
            outputs.removeLast()
        case .extra:
            expected.removeLast()
        case .duplicate:
            outputs[1] = outputs[0]
        case .wrongURL:
            expected[1] = "urn:uuid:5b985f0d-993e-4ef6-94a8-9c81d8bf5722"
        case .unprofiled:
            outputs[1] = .init(fullURL: expected[1], profile: "", measurementBounds: authored)
        case .interval:
            outputs[1].measurementBounds = try .init(start: authored.start, end: authored.start)
        case .afterAuthored:
            outputs[1].measurementBounds = try .init(sourceStart: "2026-08-28T15:32:00.1234568Z")
        case .beforeAuthored:
            outputs[1].measurementBounds = try .init(sourceStart: "2026-08-28T15:32:00.1234566Z")
        case .adapterEvidence:
            outputs[1].sourceTypeIdentifier = "provider-measurement"
        }
        #expect(throws: ServerError.self) {
            try TaskObservationGrantProjection.completeOutputs(outputs, expected: expected, authored: authored)
        }
    }
}


extension TaskObservationGrantProjectionTests {
    enum OrdinaryBoundary: CaseIterable {
        case open, closed, ended, closedAndEnded, acceptedAtClosure, acceptedAfterClosure
        case acceptedAfterEnd, startedAtEnd, startedAfterEnd, archived
    }

    @Test(arguments: OrdinaryBoundary.allCases)
    func requiresAStartBeforeTheEndAndAcceptanceBeforeClosure(_ boundary: OrdinaryBoundary) throws { // swiftlint:disable:this cyclomatic_complexity
        let accepted = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let earlier = accepted.addingTimeInterval(-0.000001)
        let later = accepted.addingTimeInterval(0.000001)
        let started = accepted.addingTimeInterval(-60)
        var lifecycle = StudyLifecycle(studyID: UUID(), version: 1)
        var end: Date?
        switch boundary {
        case .open: break
        case .closed: lifecycle.dataCollectionClosedAt = later
        case .ended: end = later
        case .closedAndEnded:
            lifecycle.dataCollectionClosedAt = later
            end = later
        case .acceptedAtClosure:
            lifecycle.dataCollectionClosedAt = accepted
            end = later
        case .acceptedAfterClosure:
            lifecycle.dataCollectionClosedAt = earlier
            end = later
        case .acceptedAfterEnd:
            lifecycle.dataCollectionClosedAt = later
            end = earlier
        case .startedAtEnd:
            lifecycle.dataCollectionClosedAt = later
            end = started
        case .startedAfterEnd:
            lifecycle.dataCollectionClosedAt = later
            end = started.addingTimeInterval(-0.000001)
        case .archived:
            lifecycle.dataCollectionClosedAt = later
            lifecycle.archivedAt = later.addingTimeInterval(1)
        }
        if [.open, .closed, .ended, .closedAndEnded, .acceptedAfterEnd].contains(boundary) {
            try TaskObservationGrantProjection.requireAcceptance(
                at: accepted, sessionStart: started, lifecycle: lifecycle, enrollmentEnd: end
            )
        } else {
            #expect(throws: ServerError.self) {
                try TaskObservationGrantProjection.requireAcceptance(
                    at: accepted, sessionStart: started, lifecycle: lifecycle, enrollmentEnd: end
                )
            }
        }
    }
}
