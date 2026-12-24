//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct CollectionOmissionIdentityTests {
    private typealias Fixture = CollectionOmissionTests
    private typealias Report = Components.Schemas.CollectionOmission

    @Test
    func canonicalIDCannotNameOtherEvidenceOrAnotherSource() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let report = Fixture.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let valid = try Self.canonical(report, sourceID: fixture.source.id)
            let wrongSource = try Self.canonical(report, sourceID: UUID())
            var changed = valid
            changed.record.sourceRecord.value = UUID().uuidString.lowercased()
            let outcomes = try await Fixture.submit([changed, wrongSource, valid, changed], fixture: fixture, on: app)
            #expect(outcomes.map(\.status) == [409, 409, nil, 409])
            #expect(try await Self.storedIDs(on: app) == [valid.omissionId])
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 1)
        }
    }

    @Test
    func randomVersionFourNativeIDIsRefused() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let report = Fixture.omission(source: fixture.source, consents: fixture.consentIDs)
            var random = report
            random.omissionId = UUID().uuidString.lowercased()
            let results = try await Fixture.submit([random, report], fixture: fixture, on: app)
            #expect(results.map(\.status) == [409, nil])
            #expect(try await Self.storedIDs(on: app) == [report.omissionId])
            #expect(try await Fixture.auditCount("collection.omission.accepted", on: app) == 1)
        }
    }

    @Test
    func unsupportedNativeUUIDsCannotCreateReceipts() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var report = Fixture.omission(source: fixture.source, consents: fixture.consentIDs)
            report.omissionId = "4215d9ae-3f1b-5c75-9f27-4598c52b48f7"
            var wrongVariant = report
            wrongVariant.omissionId = "4215d9ae-3f1b-4c75-cf27-4598c52b48f7"
            let results = try await Fixture.submit([report, wrongVariant], fixture: fixture, on: app)
            #expect(results.map(\.status) == [409, 409])
            #expect(try await Fixture.count("collection_omissions", on: app) == 0)
            #expect(try await Fixture.auditCount("collection.omission.accepted", on: app) == 0)
        }
    }
}


extension CollectionOmissionIdentityTests {
    private static func canonical(_ report: Report, sourceID: UUID) throws -> Report {
        var canonical = report
        canonical.omissionId = try report.record.deterministicNativeID(sourceID: sourceID).uuidString.lowercased()
        return canonical
    }

    private static func storedIDs(on app: Application) async throws -> Set<String> {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT omission_id FROM collection_omissions").all()
        return try Set(rows.map { try $0.decode(column: "omission_id", as: UUID.self).uuidString.lowercased() })
    }
}
