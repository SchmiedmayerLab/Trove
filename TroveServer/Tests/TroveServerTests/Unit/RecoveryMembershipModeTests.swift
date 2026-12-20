// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct RecoveryMembershipModeTests {
    @Test
    func roleChangeRequiresOneCanonicalMembershipTag() throws {
        let member = UUID()
        let tag = MembershipTag.make(member, version: 1)
        #expect(try MembershipTag.parse(tag, membershipID: member) == 1)
        for invalid in [
            "*", "W/\(tag)", "\(tag), \(tag)", MembershipTag.make(UUID(), version: 1),
            MembershipTag.make(member, version: 0), tag.replacingOccurrences(of: "-v1", with: "-v01")
        ] {
            #expect(throws: ServerError.self) { try MembershipTag.parse(invalid, membershipID: member) }
        }
    }

    @Test
    func onlyAbsentOrExplicitInactiveSettingsAllowDormantProductionConfiguration() throws {
        try RecoveryMembershipMode.requireInactiveConfiguration([:])
        try RecoveryMembershipMode.requireInactiveConfiguration(["TROVE_RECOVERY_MODE": "inactive"])
        for configuration in [
            ["TROVE_RECOVERY_MODE": "active"],
            ["RECOVERY_JOURNAL_BUCKET": "synthetic-fixture"],
            ["TROVE_RECOVERY_MODE": "inactive", "TROVE_RECOVERY_WRITER_EPOCH": "1"]
        ] {
            #expect(throws: RecoveryGateError.inactive) {
                try RecoveryMembershipMode.requireInactiveConfiguration(configuration)
            }
        }
    }
}
