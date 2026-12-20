// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


extension FrozenTaskExportTests {
    static func checkTaskEnrollment(_ data: Data, study: UUID, id: String) throws -> Data {
        let entries = try TarArchiveFixture.extract(data).entries
        // These task fixtures have no clinical ResearchSubject snapshots.
        #expect(!entries.contains { $0.path.hasPrefix("data/ResearchSubject/") })
        let context = entries.filter { $0.path.hasPrefix("definitions/") && $0.path.hasSuffix("/task-enrollments.json") }
        try #require(context.count == 1)
        let bytes = context[0].bytes
        let bundle = try StudyProjectionJSON.readResult(bytes)
        let subjects = try #require(bundle["entry"]?.array)
        try #require(subjects.count == 1)
        let subject = try #require(subjects[0]["resource"])
        let enrollment = id.lowercased()
        let studyID = study.uuidString.lowercased()
        let root = "urn:trove:study:" + studyID
        #expect(subject["resourceType"]?.string == "ResearchSubject" && subject["id"]?.string == enrollment)
        #expect(subject["status"]?.string == "on-study" && subject["period"] == nil)
        #expect(subject["identifier"]?.array?.first?["system"]?.string == root + ":enrollments")
        #expect(subject["identifier"]?.array?.first?["value"]?.string == enrollment)
        #expect(subject["individual"]?["identifier"]?["system"]?.string == root + ":participants")
        #expect(subject["individual"]?["identifier"]?["value"]?.string == enrollment)
        #expect(subject["study"]?["identifier"]?["value"]?.string == studyID)
        return bytes
    }
}
