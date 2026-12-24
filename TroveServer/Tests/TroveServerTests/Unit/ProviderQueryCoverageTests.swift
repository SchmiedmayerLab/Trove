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


struct ProviderQueryCoverageTests {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func demand(_ profile: String, _ start: TimeInterval, _ end: TimeInterval) throws -> ProviderDemand {
        try .init(
            consentID: UUID(),
            sourceToken: "getmeas:1",
            profile: profile,
            start: base.addingTimeInterval(start),
            end: base.addingTimeInterval(end)
        )
    }

    private func pieces(_ coverage: ProviderQueryCoverage) throws -> [[TimeInterval]] {
        let codec = TroveDateTranscoder()
        return try coverage.selections.map {
            let window = try $0.window
            return try [window.lowerBound, window.upperBound, codec.decode($0.since)].map { $0.timeIntervalSince(base) }
        }
    }

    @Test
    func eachProfileKeepsItsOwnMergedWindows() throws {
        let demands = try [demand("steps", 0, 100), demand("steps", 50, 150), demand("energy", 0, 40), demand("energy", 60, 100)]
        let carried = try ProviderQueryCoverage().carrying(demands, addedSince: base)
        #expect(carried.selections.map(\.profile) == ["energy", "energy", "steps"])
        #expect(try pieces(carried) == [[0, 40, 0], [60, 100, 0], [0, 150, 0]])
        #expect(try carried == ProviderQueryCoverage().carrying(demands.reversed(), addedSince: base))
        let recovered: ProviderQueryCoverage = try ProviderSQL.decode(carried.encoded, maximumBytes: ProviderQueryCoverage.maximumBytes)
        #expect(recovered == carried)
        #expect(try recovered.carries(demands))
    }

    @Test
    func aWindowKeepsItsStartOnlyWhileAConsentCarriesIt() throws {
        let narrow = try demand("steps", 100, 200)
        let first = try ProviderQueryCoverage().carrying([narrow], addedSince: base.addingTimeInterval(1000))
        let wide = try demand("steps", 0, 300)
        #expect(try !first.carries([wide]))
        let widened = try first.carrying([wide], addedSince: base.addingTimeInterval(2000))
        #expect(try pieces(widened) == [[0, 100, 2000], [100, 200, 1000], [200, 300, 2000]])
        let reduced = try widened.carrying([narrow])
        #expect(try pieces(reduced) == [[100, 200, 1000]])
        let returned = try reduced.carrying([wide], addedSince: base.addingTimeInterval(3000))
        #expect(try pieces(returned) == [[0, 100, 3000], [100, 200, 1000], [200, 300, 3000]])
        #expect(try reduced.carrying([]).selections.isEmpty)
    }

    @Test
    func aLaterConsentCannotWidenARetainedQuery() throws {
        let prior = try demand("steps", 0, 100)
        let coverage = try ProviderQueryCoverage().carrying([prior], addedSince: base)
        let wider = try demand("steps", -50, 150), energy = try demand("energy", -50, 150)
        let selected = try coverage.intersecting([wider, energy])
        #expect(selected.count == 1)
        #expect(selected.first?.start == prior.start && selected.first?.end == prior.end)
        #expect(selected.first?.consentID == wider.consentID)
        #expect(try coverage.intersecting([]).isEmpty)
    }

    @Test
    func persistedMicrosecondWindowsLeaveNoResidualGap() throws {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000.1234564)
        let demand = try ProviderDemand(
            consentID: UUID(), sourceToken: "getmeas:1", profile: "steps", start: start, end: start.addingTimeInterval(60)
        )
        let carried = try ProviderQueryCoverage().carrying([demand], addedSince: base)
        let recovered: ProviderQueryCoverage = try ProviderSQL.decode(carried.encoded)
        #expect(try recovered.carries([demand]))
        #expect(try recovered.carrying([demand], addedSince: start) == carried)
    }

    @Test
    func historyRangesFollowTheWindowsThatNeedThemAndDivideExactly() throws {
        let since = base.addingTimeInterval(100)
        let added = try ProviderQueryCoverage().carrying([demand("steps", 0, 1000), demand("energy", 60, 1000)], addedSince: since)
        let ranges = try ProviderQueryCoverage.history(of: added.selections, from: Date(timeIntervalSince1970: 0))
        #expect(try ranges.map { try pieces($0) } == [[[60, 1000, 100], [60, 1000, 100]], [[0, 60, 100]]])
        #expect(try ProviderQueryCoverage.history(of: added.selections, from: since).isEmpty)

        let (newer, older) = try #require(try ranges[0].halves())
        #expect(try pieces(newer) == [[530, 1000, 100], [530, 1000, 100]])
        #expect(try pieces(older) == [[60, 530, 100], [60, 530, 100]])
        #expect(try newer.serving(added).selections.count == 2)
        // Later measurement times are included up to the largest clock lead, not to the end of an open window.
        let lead = ProviderCheckpoint.maximumClockLead
        let open = try ProviderQueryCoverage().carrying([demand("steps", 0, 10 * lead)], addedSince: since)
        #expect(try ProviderQueryCoverage.history(of: open.selections, from: base).map { try pieces($0) } == [[[0, 100 + lead, 100]]])

        let second = try ProviderQueryCoverage().carrying([demand("steps", 0, 1)], addedSince: since)
        #expect(try second.halves() == nil)
    }
}
