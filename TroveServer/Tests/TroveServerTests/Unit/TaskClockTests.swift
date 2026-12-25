//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


struct TaskClockTests {
    @Test
    func theClockCutsTimesToTheMicrosecondsThatTheAPIStates() throws {
        let instant = try TroveDateTranscoder().decode("2026-12-25T05:34:13.294593Z")
        for fraction in [0, 0.000_000_3, 0.000_000_8] {
            let bound = TaskClock.$source.withValue({ instant.addingTimeInterval(fraction) }) { TaskClock.now() }
            #expect(bound == instant, "\(fraction)")
        }
        let now = TaskClock.now()
        #expect(try TroveDateTranscoder().decode(TroveDateTranscoder().encode(now)) == now)
    }
}
