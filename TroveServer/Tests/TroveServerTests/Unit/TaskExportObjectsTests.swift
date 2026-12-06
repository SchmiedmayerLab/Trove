// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct TaskExportObjectsTests {
    @Test
    func readsPublicationRangesIndependentlyAndRejectsShortReads() async throws {
        let spool = try TaskExportObjects.Spool()
        let first = Data(repeating: 0x31, count: 65_537)
        let second = Data(repeating: 0xC2, count: 17)
        let firstOffset = try spool.append(first)
        let secondOffset = try spool.append(second)
        #expect(firstOffset == 0)
        #expect(secondOffset == UInt64(first.count))

        async let later = spool.read(at: secondOffset, count: second.count)
        async let earlier = spool.read(at: firstOffset, count: first.count)
        let (actualSecond, actualFirst) = try await (later, earlier)
        #expect(actualFirst == first)
        #expect(actualSecond == second)
        #expect(throws: ServerError.self) { try spool.read(at: secondOffset, count: second.count + 1) }
        #expect(try spool.read(at: secondOffset, count: second.count) == second)
    }
}
