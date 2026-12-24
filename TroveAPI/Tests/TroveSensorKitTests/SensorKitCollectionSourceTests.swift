//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if os(iOS)

import Foundation
import Testing
@testable import TroveAPIClient
@testable import TroveSensorKit


struct SensorKitCollectionSourceTests {
    /// The access request and the reader use the same rule: one study requests every output.
    @Test
    func outputsSpreadAcrossStudiesDoNotPermitASource() throws {
        let fixture = SensorKitRecordingFixture()
        let complete = try fixture.snapshot(studyWindows: [(-60, nil), (-60, nil)])
        #expect(SensorKitCollectionSource.accelerometer.isPermitted(by: complete))
        var plans = complete.plans
        plans[0].windows[0].requirements.removeLast()
        plans[1].windows[0].requirements.removeFirst()
        let split = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: [fixture.journal.enrollmentID, fixture.recordingEnrollmentID])
        #expect(!SensorKitCollectionSource.accelerometer.isPermitted(by: split))
    }
}

#endif
