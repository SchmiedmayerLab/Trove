// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing


/// Keeps `docs/Collection-Coverage.md` equal to the coverage computed from the pinned inventories.
/// Set `TROVE_WRITE_COLLECTION_COVERAGE=1` to rewrite the page instead of comparing it.
struct CollectionCoverageTests {
    private typealias Matrix = CollectionCoverageMatrix

    private static let repository = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardized
    private static let page = repository.appendingPathComponent("docs/Collection-Coverage.md")

    private static func groveRevision() throws -> String {
        let data = try Data(contentsOf: repository.appendingPathComponent("TroveServer/Package.resolved"))
        let resolved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pins = try #require(resolved["pins"] as? [[String: Any]])
        let grove = try #require(pins.first { $0["identity"] as? String == "grove" })
        return try #require((grove["state"] as? [String: Any])?["revision"] as? String)
    }

    @Test
    func committedPageMatchesComputedCoverage() throws {
        let rendered = try Matrix.page(Matrix.rows(), groveRevision: Self.groveRevision())
        if ProcessInfo.processInfo.environment["TROVE_WRITE_COLLECTION_COVERAGE"] == "1" {
            try Data(rendered.utf8).write(to: Self.page, options: .atomic)
        }
        let committed = try String(contentsOf: Self.page, encoding: .utf8)
        #expect(committed == rendered, "Regenerate docs/Collection-Coverage.md with TROVE_WRITE_COLLECTION_COVERAGE=1")
    }

    @Test
    func everyRowHasExactlyOneStateAndEveryUncollectedAdmittedRowHasAnOwner() throws {
        let rows = try Matrix.rows()
        for family in Matrix.Family.allCases {
            let sources = rows.filter { $0.family == family }.map(\.source)
            #expect(!sources.isEmpty)
            #expect(Set(sources).count == sources.count)
        }
        for row in rows {
            #expect(row.coverage.isCollected == !row.collected.isEmpty, "\(row.source)")
            #expect(!row.coverage.requiresOwner || row.owner != nil, "\(row.source)")
        }
        #expect(rows.contains { $0.coverage == .full && $0.family == .healthKit })
        #expect(rows.contains { $0.coverage == .full && $0.family == .sensorKit })
        #expect(rows.contains { $0.coverage == .full && $0.family == .provider })
    }

    @Test
    func acquisitionFollowUpOwnsExactGoogleHealthAndOuraRows() throws {
        let googleHealth = [
            "steps", "distance", "active-energy-burned", "weight", "body-fat", "height", "vo2-max",
            "daily-oxygen-saturation", "heart-rate-variability", "daily-resting-heart-rate", "daily-respiratory-rate",
            "blood-glucose", "core-body-temperature", "floors", "basal-energy-burned", "sleep", "exercise", "heart-rate"
        ]
        let oura = [
            "daily_activity", "sleep", "daily_spo2", "workout", "vO2_max", "daily_cardiovascular_age", "daily_readiness", "heartrate"
        ]
        let expected = Set(googleHealth.map { "google-health-api `\($0)`" } + oura.map { "oura `\($0)`" })
        let owned = try Matrix.rows().filter { $0.owner == .trove(357) }

        #expect(Set(owned.map(\.source)) == expected)
    }
}
