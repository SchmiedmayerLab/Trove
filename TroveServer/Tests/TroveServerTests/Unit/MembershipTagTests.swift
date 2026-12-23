// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct MembershipTagTests {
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
}
