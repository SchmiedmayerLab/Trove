//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import HealthKit
import Testing
@testable import Trove
import TroveAPIClient
import TroveHealthKit


@MainActor
struct HealthDataStreamAccessTests {
    @Test
    func missingAccessForOneStreamDoesNotHoldBackTheOthers() async throws {
        let requested = Set(try HealthKitAcquisition.readTypes(for: .heartRate))
        let readable = try await HealthDataSession.streamsWithRequestedAccess([.heartRate, .bodyWeight]) { $0.isSubset(of: requested) }
        #expect(readable == [.heartRate])
    }

    @Test
    func onlyStreamsWithRequestedAccessAreRead() async throws {
        let streams: [HealthKitQueryDefinition.Stream] = [.heartRate, .sleepStage]
        #expect(try await HealthDataSession.streamsWithRequestedAccess(streams) { _ in true } == Set(streams))
        #expect(try await HealthDataSession.streamsWithRequestedAccess(streams) { _ in false }.isEmpty)
        #expect(try await HealthDataSession.streamsWithRequestedAccess([]) { _ in false }.isEmpty)
    }
}
