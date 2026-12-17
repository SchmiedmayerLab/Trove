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
    func canonicalIdentityRecoversTheHistoricalRowAndAuthorizesTheExpandedScope() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let legacy = Fixture.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let initial = try #require(try await Fixture.submit([legacy], fixture: fixture, on: app).first?.receipt)
            var recovery = try Self.canonical(legacy, sourceID: fixture.source.id)
            recovery.consentIds = fixture.consentIDs.map { $0.uuidString.lowercased() }

            var unauthorized = recovery
            unauthorized.consentIds.append(UUID().uuidString.lowercased())
            let refused = try await Fixture.submit([unauthorized], fixture: fixture, on: app)
            #expect(refused.first?.status == 404)
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 1)

            let recovered = try #require(try await Fixture.submit([recovery], fixture: fixture, on: app).first?.receipt)
            #expect(recovered.omissionId == recovery.omissionId)
            #expect(recovered.receivedAt == initial.receivedAt)
            #expect(recovered.retainedConsentIds == recovery.consentIds.sorted())
            let staleLegacy = Self.withNewRandomID(legacy)
            let retries = try await Fixture.submit([staleLegacy, recovery, legacy], fixture: fixture, on: app)
            #expect(retries[0].status == 409)
            #expect(retries[1].receipt == recovered)
            #expect(retries[2].receipt == initial)
            #expect(try await Fixture.count("collection_omissions", on: app) == 1)
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 2)
            #expect(try await Self.storedIDs(on: app) == [legacy.omissionId])
        }
    }

    @Test
    func canonicalFirstPreventsAQueuedLegacyIDFromCreatingAnotherRow() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let legacy = Fixture.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let canonical = try Self.canonical(legacy, sourceID: fixture.source.id)
            let results = try await Fixture.submit([canonical, legacy, canonical], fixture: fixture, on: app)
            let receipt = try #require(results[0].receipt)
            #expect(results[1].status == 409)
            #expect(results[2].receipt == receipt)
            #expect(try await Self.storedIDs(on: app) == [canonical.omissionId])
        }
    }

    @Test
    func canonicalIDCannotNameOtherEvidenceOrAnotherSource() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let legacy = Fixture.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let valid = try Self.canonical(legacy, sourceID: fixture.source.id)
            let wrongSource = try Self.canonical(legacy, sourceID: UUID())
            var changed = valid
            changed.record.sourceRecord.value = UUID().uuidString.lowercased()
            let outcomes = try await Fixture.submit([legacy, changed, wrongSource, valid, changed], fixture: fixture, on: app)
            #expect(outcomes.map(\.status) == [nil, 409, 409, nil, 409])
            #expect(try await Self.storedIDs(on: app) == [legacy.omissionId])
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 1)
        }
    }

    @Test
    func ambiguousLegacyRowsRefuseRecoveryAndKeepEachDirectReceipt() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let original = Fixture.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let first = try #require(try await Fixture.submit([original], fixture: fixture, on: app).first?.receipt)
            let second = Self.withNewRandomID(original)
            try await Self.seedHistoricalCopy(of: original, as: second, on: app)
            let canonical = try Self.canonical(original, sourceID: fixture.source.id)

            let retries = try await Fixture.submit([canonical, original, second], fixture: fixture, on: app)
            #expect(retries[0].status == 409)
            #expect(retries[1].receipt == first)
            #expect(retries[2].receipt?.omissionId == second.omissionId)
            #expect(try await Self.storedIDs(on: app) == Set([original.omissionId, second.omissionId]))
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 2)
        }
    }

    @Test(arguments: [SourceRepositoryKind.healthKit, .sensorKit])
    func legacyNativeReceiptRequiresExactEvidenceAndRetainedTargets(repository: SourceRepositoryKind) async throws {
        try await TestApp.withApp { app, _ in
            let profile: CollectionObservationProfile = repository == .sensorKit ? .onWrist : .heartRate
            let token = try #require(profile.nativeSourceTypeIdentifier)
            let requirements = [CollectionRequirement(profile: profile.rawValue, sourceKind: .participantApp, sourceTypeIdentifier: token)]
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app, requirements: [requirements, requirements], repositoryKind: repository
            )
            let legacy = Self.legacyReport(fixture: fixture, repository: repository, profile: profile, token: token)
            let receivedAt = Date().flooredToSecond
            try await Self.seedLegacyReceipt(legacy, fixture: fixture, receivedAt: receivedAt, on: app)

            var changed = legacy
            changed.record.sourceRecord.value = UUID().uuidString.lowercased()
            var expanded = legacy
            expanded.consentIds.append(fixture.consentIDs[1].uuidString.lowercased())
            var addedOnly = legacy
            addedOnly.consentIds = [fixture.consentIDs[1].uuidString.lowercased()]
            let canonical = try Self.canonical(legacy, sourceID: fixture.source.id)
            let results = try await Fixture.submit(
                [legacy, changed, expanded, addedOnly, canonical, Self.withNewRandomID(legacy), legacy], fixture: fixture, on: app
            )
            #expect(results.map(\.status) == [nil, 403, 403, 403, 403, 403, nil])
            let receipt = try #require(results.first?.receipt)
            #expect(receipt.omissionId == legacy.omissionId)
            #expect(receipt.sourceId == fixture.source.id.uuidString.lowercased())
            #expect(receipt.receivedAt == receivedAt)
            #expect(receipt.retainedConsentIds == legacy.consentIds)
            #expect(receipt.closedConsentIds?.isEmpty == true)
            #expect(results.last?.receipt == receipt)
            try await Self.expectLegacyReceiptFenced(legacy, fixture: fixture, on: app)
            #expect(try await Self.storedIDs(on: app) == [legacy.omissionId])
            #expect(try await Fixture.count("collection_omission_reasons", on: app) == 1)
            #expect(try await Fixture.count("collection_omission_targets", on: app) == 1)
            #expect(try await Fixture.auditCount("collection.omission.accepted", on: app) == 0)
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
    private static func seedLegacyReceipt(
        _ report: Report, fixture: ClinicalEventStoreTests.Fixture, receivedAt: Date, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let entry = try CollectionOmissionEntry(report)
        let reason = try #require(entry.reasons.first)
        let rowID = UUID()
        let digest = try entry.contentSHA256
        try await sql.raw("""
            INSERT INTO collection_omissions (id, source_id, participant_id, omission_id, kind, profile, source_type_identifier,
                record_system, record_value, effective_start, effective_end, content_sha256, received_at)
            VALUES (\(bind: rowID), \(bind: fixture.source.id), \(bind: fixture.source.participantID), \(bind: entry.omissionID),
                \(bind: entry.kind.rawValue), \(bind: entry.profile), \(bind: entry.sourceTypeIdentifier), \(bind: entry.recordSystem),
                \(bind: entry.recordValue), \(bind: entry.effectiveStart), \(bind: entry.effectiveEnd), \(bind: digest), \(bind: receivedAt))
            """)
            .run()
        try await sql.raw("""
            INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
            VALUES (\(bind: rowID), 0, \(bind: reason.code), \(bind: reason.location))
            """)
            .run()
        try await sql.raw("""
            INSERT INTO collection_omission_targets
                (omission_id, consent_id, enrollment_id, study_id, participant_id, publication_id, revision, accepted_at, admission_ordinal)
            SELECT \(bind: rowID), c.id, e.id, e.study_id, e.participant_id, p.id, c.revision, \(bind: receivedAt), 1
            FROM enrollment_consents c
            JOIN enrollments e ON c.enrollment_id = e.id
            JOIN published_studies p ON p.study_id = e.study_id AND p.revision = c.revision
            WHERE c.id = \(bind: fixture.consentIDs[0])
            """)
            .run()
    }

    private static func expectLegacyReceiptFenced(
        _ report: Report, fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let id = UUID()
            let otherSource = try await app.grove[SourceBindingService.self].registerSource(
                registrationID: id, repositoryKind: fixture.source.repositoryKind == .sensorKit ? .healthKit : .sensorKit
            )
            let result = try await app.grove[ClinicalEventService.self].acceptOmissions(
                [report], sourceID: otherSource.id, installation: SourceBindingFixture.proof(id)
            )
            #expect(result.first?.status == 403)
        }
        let subject = "other-omission-owner"
        try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        let other = AuthContext(
            issuer: TestApp.participantIssuer,
            subject: subject,
            email: "other-omission-owner@example.test",
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
        await #expect {
            try await AuthContext.$current.withValue(other) {
                try await app.grove[ClinicalEventService.self].acceptOmissions(
                    [report], sourceID: fixture.source.id, installation: fixture.installation
                )
            }
        } throws: { ($0 as? ServerError)?.status.code == 404 }
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await app.grove[SourceInstallationService.self].revoke(registrationID: fixture.installationID)
        }
        await #expect {
            try await Fixture.submit([report], fixture: fixture, on: app)
        } throws: { ($0 as? ServerError)?.status.code == 409 }
    }

    private static func legacyReport(
        fixture: ClinicalEventStoreTests.Fixture, repository: SourceRepositoryKind, profile: CollectionObservationProfile, token: String
    ) -> Report {
        var legacy = Fixture.omission(
            source: fixture.source, consents: [fixture.consentIDs[0]], profile: profile.rawValue, sourceType: token
        )
        if repository == .sensorKit {
            legacy.record.effectiveEnd = legacy.record.effectiveStart
        } else {
            // The earlier receiver admitted HealthKit evidence without checking its namespace.
            legacy.record.sourceRecord.system = "https://example.org/legacy-native-record"
        }
        return legacy
    }

    private static func canonical(_ report: Report, sourceID: UUID) throws -> Report {
        var canonical = report
        canonical.omissionId = try report.record.deterministicNativeID(sourceID: sourceID).uuidString.lowercased()
        return canonical
    }

    private static func withNewRandomID(_ report: Report) -> Report {
        var other = report
        other.omissionId = UUID().uuidString.lowercased()
        return other
    }

    private static func storedIDs(on app: Application) async throws -> Set<String> {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT omission_id FROM collection_omissions").all()
        return try Set(rows.map { try $0.decode(column: "omission_id", as: UUID.self).uuidString.lowercased() })
    }

    private static func seedHistoricalCopy(of original: Report, as duplicate: Report, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let originalID = try original.omissionId.requireId()
        let duplicateID = try duplicate.omissionId.requireId()
        let rowID = UUID()
        try await sql.raw("""
            INSERT INTO collection_omissions (id, source_id, participant_id, provider_connection_id, omission_id, kind, profile,
                source_type_identifier, record_system, record_value, effective_start, effective_end, content_sha256, received_at)
            SELECT \(bind: rowID), source_id, participant_id, provider_connection_id, \(bind: duplicateID), kind, profile,
                source_type_identifier, record_system, record_value, effective_start, effective_end, content_sha256, received_at
            FROM collection_omissions WHERE omission_id = \(bind: originalID)
            """)
            .run()
        try await sql.raw("""
            INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
            SELECT \(bind: rowID), r.ordinal, r.code, r.location
            FROM collection_omission_reasons r JOIN collection_omissions o ON o.id = r.omission_id
            WHERE o.omission_id = \(bind: originalID)
            """)
            .run()
        let previous = CreateCollectionOmissions.latestAdmission(study: "t.study_id")
        try await sql.raw("""
            INSERT INTO collection_omission_targets
                (omission_id, consent_id, enrollment_id, study_id, participant_id, publication_id, revision, accepted_at, admission_ordinal)
            SELECT \(bind: rowID), t.consent_id, t.enrollment_id, t.study_id, t.participant_id, t.publication_id, t.revision, t.accepted_at,
                (\(previous)) + 1
            FROM collection_omission_targets t JOIN collection_omissions o ON o.id = t.omission_id
            WHERE o.omission_id = \(bind: originalID)
            """)
            .run()
    }
}
