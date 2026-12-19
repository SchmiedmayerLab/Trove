// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import Testing
@testable import TroveServer


struct FHIRValidationShadowTests {
    private func bytes(_ name: String = "ImmutablePointEvent") throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    @Test
    func disabledAndDisagreeingComparisonsPreserveTheOfficialProjection() throws {
        let shadow = FHIRValidationShadow { .invalid }
        let raw = try bytes()
        let identity = "synthetic-official"
        let disabled = try FHIRPointProjection.project(
            validatedBytes: raw, validatorIdentity: identity, live: .init(path: .participant, observer: nil)
        )
        #expect(shadow.count(.nativeInvalid, path: .participant) == 0)
        let observed = try FHIRPointProjection.project(
            validatedBytes: raw, validatorIdentity: identity, live: .init(path: .participant, observer: shadow)
        )
        #expect(shadow.count(.nativeInvalid, path: .participant) == 1)
        #expect(observed.rawBytes == raw && disabled.rawBytes == raw)
        #expect(observed.validatorIdentity == identity && disabled.validatorIdentity == identity)
        #expect(observed.outputs.first?.value.quantityValue == disabled.outputs.first?.value.quantityValue)
    }

    @Test(arguments: [false, true])
    func alreadyCancelledLiveProjectionMatchesTheOrdinaryEntry(enabled: Bool) async throws {
        let raw = try bytes()
        let observer = enabled ? FHIRValidationShadow { .invalid } : nil
        let baseline = try FHIRPointProjection.project(validatedBytes: raw, validatorIdentity: "official")
        let event = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FHIRPointProjection.project(
                validatedBytes: raw, validatorIdentity: "official", live: .init(path: .participant, observer: observer)
            )
        }.value
        #expect(event.rawBytes == baseline.rawBytes && event.validatorIdentity == baseline.validatorIdentity)
        #expect(event.eventIdentifierValue == baseline.eventIdentifierValue)
        if let observer {
            #expect(observer.count(.cancelled, path: .participant) == 1)
            #expect(observer.count(.nativeInvalid, path: .participant) == 0)
        }
    }

    @Test
    func comparesTheSameGraphOnlyWithinTheInclusiveByteBudget() throws {
        var raw = try bytes()
        try #require(raw.count < FHIRValidationShadow.maximumBytes)
        raw.append(Data(repeating: 32, count: FHIRValidationShadow.maximumBytes - raw.count))
        let shadow = FHIRValidationShadow()
        let graph = try shadow.activeGraph(validating: raw, path: .participant)
        let category: FHIRValidationShadow.Category = switch WearableProfileValidator.validate(graph: graph).outcome {
        case .valid: .nativeValid
        case .invalid: .nativeInvalid
        case .indeterminate: .nativeIndeterminate
        }
        #expect(shadow.count(category, path: .participant) == 1)
        raw.append(32)
        let result = try FHIRPointProjection.project(
            validatedBytes: raw, validatorIdentity: "test", live: .init(path: .participant, observer: shadow)
        )
        #expect(result.rawBytes == raw)
        #expect(result.validatorIdentity == "test")
        #expect(shadow.count(.oversized, path: .participant) == 1)
        #expect(shadow.count(category, path: .participant) == 1)
    }

    @Test
    func occupiedParticipantPermitDropsProviderWorkUntilReleased() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let shadow = FHIRValidationShadow {
            entered.signal()
            #expect(release.wait(timeout: .now() + 5) == .success)
            return .indeterminate
        }
        let raw = try bytes()
        DispatchQueue.global().async {
            do {
                _ = try shadow.activeGraph(validating: raw, path: .participant)
            } catch {
                Issue.record(error)
            }
            finished.signal()
        }
        try #require(entered.wait(timeout: .now() + 5) == .success)
        for path in [FHIRValidationShadow.Path.providerStage, .providerDrain] {
            let result = try FHIRPointProjection.project(
                validatedBytes: raw, validatorIdentity: "official", live: .init(path: path, observer: shadow)
            )
            #expect(result.rawBytes == raw && result.validatorIdentity == "official")
        }
        release.signal()
        try #require(finished.wait(timeout: .now() + 5) == .success)
        for path in [FHIRValidationShadow.Path.providerStage, .providerDrain] {
            #expect(shadow.count(.saturated, path: path) == 1)
            #expect(shadow.count(.nativeIndeterminate, path: path) == 0)
        }
        #expect(shadow.count(.nativeIndeterminate, path: .participant) == 1)
        release.signal()
        _ = try shadow.activeGraph(validating: raw, path: .providerDrain)
        #expect(shadow.count(.nativeIndeterminate, path: .providerDrain) == 1)
    }

    @Test
    func graphFailureReleasesReservationWithoutProducingAVerdict() throws {
        let shadow = FHIRValidationShadow { .valid }
        #expect(throws: ExchangeGraphError.self) {
            try shadow.activeGraph(validating: Data("{}".utf8), path: .providerStage)
        }
        for category in FHIRValidationShadow.Category.allCases {
            #expect(shadow.count(category, path: .providerStage) == 0)
        }
        _ = try shadow.activeGraph(validating: bytes(), path: .providerDrain)
        #expect(shadow.count(.nativeValid, path: .providerDrain) == 1)
    }

    @Test
    func cancellationDuringComparisonDiscardsTheVerdictAndPreservesProjection() async throws {
        let shadow = FHIRValidationShadow {
            withUnsafeCurrentTask { $0?.cancel() }
            return .valid
        }
        let raw = try bytes()
        for path in [FHIRValidationShadow.Path.participant, .providerStage, .providerDrain] {
            let task = Task {
                let event = try FHIRPointProjection.project(validatedBytes: raw, validatorIdentity: "test", live: .init(path: path, observer: shadow))
                #expect(Task.isCancelled)
                return event
            }
            let event = try await task.value
            #expect(event.rawBytes == raw && event.validatorIdentity == "test")
            #expect(shadow.count(.cancelled, path: path) == 1)
            #expect(shadow.count(.nativeValid, path: path) == 0)
        }
    }

    @Test
    func retractionsAndRecordingGraphsBypassNativeComparison() throws {
        let shadow = FHIRValidationShadow { .invalid }
        let retraction = try RetractionEventFixture.bytes(activeBytes: bytes())
        _ = try FHIRPointProjection.project(
            validatedBytes: retraction, validatorIdentity: "test", live: .init(path: .participant, observer: shadow)
        )
        _ = try shadow.activeGraph(validating: bytes("HealthKitHeartbeatSeriesWriterRecordEvent"), path: .participant)
        for category in FHIRValidationShadow.Category.allCases {
            #expect(shadow.count(category, path: .participant) == 0)
        }
        _ = try shadow.activeGraph(validating: bytes(), path: .participant)
        #expect(shadow.count(.nativeInvalid, path: .participant) == 1)
    }
}
