//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


struct CollectionOmissionTests {
    @Test
    func omissionIsRetainedPerTargetAndAnExactRetryReturnsTheOriginalReceipt() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let omission = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            let first = try await Self.submit([omission], fixture: fixture, on: app)
            let receipt = try #require(first.first?.receipt)
            #expect(receipt.omissionId == omission.omissionId && receipt.sourceId == fixture.source.id.uuidString.lowercased())
            #expect(receipt.retainedConsentIds == omission.consentIds.sorted())
            #expect(receipt.closedConsentIds.isEmpty)
            let retry = try await Self.submit([omission], fixture: fixture, on: app)
            #expect(retry.first?.receipt == receipt)
            #expect(try await Self.count("collection_omissions", on: app) == 1)
            #expect(try await Self.count("collection_omission_targets", on: app) == 2)
            #expect(try await Self.count("collection_omission_reasons", on: app) == 1)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 1)
        }
    }

    @Test
    func otherContentUnderTheSameIdentityIsRefused() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let omission = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            _ = try await Self.submit([omission], fixture: fixture, on: app)
            var changed = omission
            changed.record.reasons = [.init(code: "mobile-input.value-shape-invalid", location: "HKSample.value")]
            let results = try await Self.submit([changed], fixture: fixture, on: app)
            #expect(results.first?.status == 409)
            #expect(try await Self.count("collection_omission_reasons", on: app) == 1)
        }
    }

    @Test
    func aLaterRetryAddsAnAuthorizedTarget() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var omission = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let first = try await Self.submit([omission], fixture: fixture, on: app)
            let receipt = try #require(first.first?.receipt)

            var unknownTarget = omission
            unknownTarget.consentIds.append(UUID().uuidString.lowercased())
            let refused = try await Self.submit([unknownTarget], fixture: fixture, on: app)
            #expect(refused.first?.status == 404)
            #expect(try await Self.count("collection_omission_targets", on: app) == 1)

            omission.consentIds = fixture.consentIDs.map { $0.uuidString.lowercased() }
            let expanded = try await Self.submit([omission], fixture: fixture, on: app)
            var expected = receipt
            expected.retainedConsentIds = omission.consentIds.sorted()
            #expect(expanded.first?.receipt == expected)
            #expect(try await Self.count("collection_omission_targets", on: app) == 2)

            var subsetSubmission = omission
            subsetSubmission.consentIds = [fixture.consentIDs[1].uuidString.lowercased()]
            let subset = try CollectionOmissionEntry(subsetSubmission)
            let outcome = try await Self.retain(subset, fixture: fixture, on: app)
            guard case .retained(let subsetReceipt) = outcome else {
                Issue.record("An already retained target must return its original receipt")
                return
            }
            #expect(subsetReceipt.receivedAt == receipt.receivedAt)
            #expect(subsetReceipt.retainedConsentIDs == [fixture.consentIDs[1]])
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 2)

            let additional = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let additionalResults = try await Self.submit([additional], fixture: fixture, on: app)
            try #require(additionalResults.first?.receipt != nil)
            let prefixes = try await Self.admissionPrefixes(studyIDs: fixture.studyIDs, on: app)
            #expect(prefixes == [[1, 2], [1]])
        }
    }

    @Test
    func targetsAreAuthorizedLikeRecordOutputs() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            let now = Date()
            let cases: [(Components.Schemas.CollectionOmission, Int)] = [
                (Self.omission(source: fixture.source, consents: [fixture.consentIDs[1]]), 404),
                (Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: now.addingTimeInterval(3600)), 403),
                (Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: now.addingTimeInterval(-86_400 * 30)), 403),
                (Self.omission(
                    source: fixture.source, consents: [fixture.consentIDs[0]], profile: CollectionObservationProfile.bodyWeight.rawValue
                ), 403),
                (Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]], sourceType: "HKQuantityTypeIdentifierStepCount"), 403),
                (Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]], code: "Not A Code"), 400)
            ]
            let results = try await Self.submit(cases.map(\.0), fixture: fixture, on: app)
            #expect(results.map(\.status) == cases.map { Optional($0.1) })
            #expect(try await Self.count("collection_omissions", on: app) == 0)
        }
    }

    @Test(arguments: [SourceRepositoryKind.healthKit, .sensorKit])
    func nativeOmissionsRequireTheRegisteredRepository(repository: SourceRepositoryKind) async throws {
        try await TestApp.withApp { app, _ in
            let healthProfile = CollectionObservationProfile.heartRate
            let sensorProfile = CollectionObservationProfile.onWrist
            let healthToken = try #require(healthProfile.nativeSourceTypeIdentifier)
            let sensorToken = try #require(sensorProfile.nativeSourceTypeIdentifier)
            let requirements = [
                CollectionRequirement(profile: healthProfile.rawValue, sourceKind: .participantApp, sourceTypeIdentifier: healthToken),
                CollectionRequirement(profile: sensorProfile.rawValue, sourceKind: .participantApp, sourceTypeIdentifier: sensorToken)
            ]
            let fixture = try await ClinicalEventStoreTests.prepare(
                on: app, requirements: [requirements, requirements], repositoryKind: repository
            )
            let health = Self.omission(source: fixture.source, consents: fixture.consentIDs, profile: healthProfile.rawValue, sourceType: healthToken)
            var sensor = Self.omission(source: fixture.source, consents: fixture.consentIDs, profile: sensorProfile.rawValue, sourceType: sensorToken)
            sensor.record.effectiveEnd = sensor.record.effectiveStart
            sensor = Self.identified(sensor, source: fixture.source)
            let (matching, foreign) = repository == .healthKit ? (health, sensor) : (sensor, health)
            let results = try await Self.submit([foreign, matching, matching], fixture: fixture, on: app)
            #expect(results[0].status == 403)
            if repository == .sensorKit {
                #expect(results.map(\.status) == [403, 403, 403])
                #expect(try await Self.count("collection_omissions", on: app) == 0)
                return
            }
            let receipt = try #require(results[1].receipt)
            #expect(results[2].receipt == receipt)
            #expect(try await Self.count("collection_omissions", on: app) == 1)
            #expect(try await Self.count("collection_omission_reasons", on: app) == 1)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 1)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL row locks"))
    func reasonInsertRequiresAVisibleReceiptBeforeReadingTargets() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let id = UUID()
            let reason: SQLQueryString = """
                INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
                VALUES (\(bind: id), 0, 'mobile-input.value-outside-domain', 'HKSample.value')
                """
            try await app.db.transaction { writer in
                let sql = try #require(writer as? any SQLDatabase)
                try await Self.insertReceipt(id: id, sourceID: fixture.source.id, on: sql)
                // A competing reason cannot see this receipt and has to fail before trying to read targets.
                try await sql.raw("LOCK TABLE collection_omission_targets IN ACCESS EXCLUSIVE MODE").run()
                await #expect {
                    try await app.db.transaction { competitor in
                        let competingSQL = try #require(competitor as? any SQLDatabase)
                        try await competingSQL.raw("SET LOCAL lock_timeout = '1s'").run()
                        try await competingSQL.raw(reason).run()
                    }
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23503" }
            }
            #expect(try await Self.count("collection_omission_reasons", on: app) == 0)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(reason).run()
            #expect(try await Self.count("collection_omission_reasons", on: app) == 1)
        }
    }

    @Test
    func withdrawnEnrollmentRefusesNewOmissionsAndHidesRetainedOnes() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await Self.submit([Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])], fixture: fixture, on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
            let refused = try await Self.submit([Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])], fixture: fixture, on: app)
            #expect(refused.first?.status == 403)
            let page = try await Self.page(fixture.studyIDs[0], bearer: bearer, on: app)
            #expect(page.total == 0 && page.counts.isEmpty && page.omissions.isEmpty)
        }
    }

    @Test
    func studyPageCountsReasonsPerStudyAndPagesNewestFirst() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let both = Self.omission(
                source: fixture.source,
                consents: fixture.consentIDs,
                reasons: [
                    .init(code: "mobile-omission.source-offset", location: "Observation.effectiveDateTime"),
                    .init(code: "mobile-omission.unmodeled-metadata", location: "HKSample.metadata")
                ],
                kind: .fieldsOmitted
            )
            let onlyFirst = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            _ = try await Self.submit([both], fixture: fixture, on: app)
            _ = try await Self.submit([onlyFirst], fixture: fixture, on: app)
            let first = try await Self.page(fixture.studyIDs[0], bearer: bearer, on: app, query: "?limit=1")
            #expect(first.total == 2 && first.omissions.count == 1)
            #expect(Set(first.counts.map(\.code)) == [
                "mobile-omission.source-offset", "mobile-omission.unmodeled-metadata", "mobile-input.value-outside-domain"
            ])
            #expect(first.counts.allSatisfy { $0.count == 1 })
            #expect(first.omissions.first?.subject == fixture.enrollmentIDs[0].uuidString.lowercased())
            #expect(first.omissions.first?.origin == .participantApp)
            let next = try #require(first.nextBefore)
            let second = try await Self.page(fixture.studyIDs[0], bearer: bearer, on: app, query: "?limit=1&before=\(next)")
            #expect(second.omissions.count == 1 && second.nextBefore == nil)
            #expect(Set((first.omissions + second.omissions).map(\.record.kind)) == [.recordRefused, .fieldsOmitted])
            let other = try await Self.page(fixture.studyIDs[1], bearer: bearer, on: app)
            #expect(other.total == 1 && other.omissions.first?.record.kind == .fieldsOmitted)
            #expect(other.omissions.first?.subject == fixture.enrollmentIDs[1].uuidString.lowercased())
            #expect(try await Self.auditCount("study.omissions.disclosure", on: app) == 3)
        }
    }

    @Test
    func omissionReadRequiresTheStudyDataCapability() async throws {
        try await TestApp.withApp(token: .researcher(groups: ["/Test Group/researcher"])) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await Self.submit([Self.omission(source: fixture.source, consents: fixture.consentIDs)], fixture: fixture, on: app)
            try await app.test(.GET, "\(apiBasePath)/studies/\(fixture.studyIDs[0])/data/omissions", beforeRequest: { $0.bearerAuth(bearer) }) {
                #expect($0.status == .forbidden)
                #expect(!$0.body.string.contains("mobile-input"))
            }
            #expect(try await Self.auditCount("study.omissions.disclosure", on: app) == 0)
        }
    }

    @Test
    func participantRouteRequiresTheInstallationAndReturnsOrderedOutcomes() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant")) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let submission = Components.Schemas.CollectionOmissionSubmission(omissions: [
                Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]]), Self.omission(source: fixture.source, consents: [UUID()])
            ])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var value = encoder.singleValueContainer()
                try value.encode(TroveDateTranscoder().encode(date))
            }
            let body = try encoder.encode(submission)
            let path = "\(apiBasePath)/participant/sources/\(fixture.source.id)/omissions"
            for authenticated in [false, true] {
                try await app.test(.POST, path, beforeRequest: {
                    $0.bearerAuth(authenticated ? token : nil)
                    $0.sourceInstallation(authenticated ? UUID() : fixture.installationID)
                    $0.headers.contentType = .json
                    $0.body = .init(data: body)
                }) { #expect($0.status == (authenticated ? .forbidden : .unauthorized)) }
            }
            #expect(try await Self.count("collection_omissions", on: app) == 0)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 0)
            try await app.test(.POST, path, beforeRequest: {
                $0.bearerAuth(token)
                $0.sourceInstallation(fixture.installationID)
                $0.headers.contentType = .json
                $0.body = .init(data: body)
            }) { response in
                try #require(response.status == .ok)
                try Self.expectScopedReceipt(Data(response.body.readableBytesView), retained: submission.omissions[0].consentIds)
            }
            #expect(try await Self.count("collection_omissions", on: app) == 1)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 1)
        }
    }
}


extension CollectionOmissionTests {
    private static func expectScopedReceipt(_ body: Data, retained: [String]) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try TroveDateTranscoder().decode($0.singleValueContainer().decode(String.self)) }
        let results = try decoder.decode([Components.Schemas.CollectionOmissionResult].self, from: body)
        #expect(results.map(\.status) == [nil, 404])
        let result = try #require(results.first?.receipt)
        #expect(result.retainedConsentIds == retained)
        #expect(result.closedConsentIds.isEmpty)
        let objects = try #require(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        let receipt = try #require(objects.first)
        #expect(Set(receipt.keys) == ["omissionId", "sourceId", "receivedAt", "retainedConsentIds", "closedConsentIds"])
    }

    private static func retain(
        _ entry: CollectionOmissionEntry, fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws -> CollectionOmissionStore.Outcome {
        try await CollectionOmissionStore.admissionTransaction(on: app.db) { transaction in
            let context = ClinicalEventStoreTests.participant
            let source = try await ClinicalEventStore(database: transaction)
                .lockSourceOwner(sourceID: fixture.source.id, context: context, on: transaction)
            return try await CollectionOmissionStore(
                database: transaction, source: source, auditContext: context.auditContext, providerConnection: nil
            ).retain(entry)
        }
    }

    private static func admissionPrefixes(studyIDs: [UUID], on app: Application) async throws -> [[Int64]] {
        let sql = try #require(app.db as? any SQLDatabase)
        var prefixes: [[Int64]] = []
        for studyID in studyIDs {
            let rows = try await sql.raw("""
                SELECT admission_ordinal FROM collection_omission_targets
                WHERE study_id = \(bind: studyID) ORDER BY admission_ordinal
                """)
                .all()
            try prefixes.append(rows.map { try $0.decode(column: "admission_ordinal", as: Int64.self) })
        }
        return prefixes
    }

    static func insertReceipt(
        id: UUID, sourceID: UUID, on sql: any SQLDatabase, connectionID: UUID? = nil
    ) async throws {
        try await sql.raw("""
            INSERT INTO collection_omissions (id, source_id, participant_id, provider_connection_id, omission_id, kind, profile,
                source_type_identifier, record_system, record_value, effective_start, content_sha256, received_at)
            SELECT \(bind: id), id, participant_id, \(bind: connectionID), \(bind: UUID()), 'record-refused', 'urn:test:profile',
                'test-token', 'urn:test:record', 'synthetic', CURRENT_TIMESTAMP, \(bind: String(repeating: "a", count: 64)), CURRENT_TIMESTAMP
            FROM source_bindings WHERE id = \(bind: sourceID)
            """)
            .run()
    }

    /// An empty `reasons` list selects the single default reason built from `code`.
    static func omission(
        source: SourceBinding?,
        consents: [UUID],
        start: Date = Date(),
        profile: String = CollectionObservationProfile.heartRate.rawValue,
        sourceType: String = "HKQuantityTypeIdentifierHeartRate",
        code: String = "mobile-input.value-outside-domain",
        reasons: [Components.Schemas.CollectionOmissionReason] = [],
        kind: Components.Schemas.CollectionOmissionKind = .recordRefused
    ) -> Components.Schemas.CollectionOmission {
        let root = source?.identifierRoot ?? "https://trove.test"
        let repository = source?.repositoryKind.rawValue ?? "healthkit"
        let report = Components.Schemas.CollectionOmission(
            omissionId: UUID().uuidString.lowercased(),
            record: .init(
                kind: kind,
                profile: profile,
                sourceTypeIdentifier: sourceType,
                sourceRecord: .init(
                    system: root + "/NamingSystem/" + repository + "-native-record",
                    value: UUID().uuidString.lowercased()
                ),
                effectiveStart: start,
                reasons: reasons.isEmpty ? [.init(code: code, location: "HKSample.value")] : reasons
            ),
            consentIds: consents.map { $0.uuidString.lowercased() }
        )
        return identified(report, source: source)
    }

    /// Gives native evidence the version 8 identity the participant app derives from its source and record.
    /// A report without a source, as a provider writes it, keeps its random identity.
    static func identified(
        _ report: Components.Schemas.CollectionOmission, source: SourceBinding?
    ) -> Components.Schemas.CollectionOmission {
        guard let source, let id = try? report.record.deterministicNativeID(sourceID: source.id) else {
            return report
        }
        var identified = report
        identified.omissionId = id.uuidString.lowercased()
        return identified
    }

    static func submit(
        _ omissions: [Components.Schemas.CollectionOmission], fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws -> [Components.Schemas.CollectionOmissionResult] {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            try await app.grove[ClinicalEventService.self].acceptOmissions(omissions, sourceID: fixture.source.id, installation: fixture.installation)
        }
    }

    static func page(
        _ studyID: UUID, bearer: String?, on app: Application, query: String = ""
    ) async throws -> Components.Schemas.StudyOmissionPage {
        var page: Components.Schemas.StudyOmissionPage?
        try await app.test(.GET, "\(apiBasePath)/studies/\(studyID)/data/omissions\(query)", beforeRequest: { $0.bearerAuth(bearer) }) {
            #expect($0.status == .ok)
            #expect($0.headers.first(name: .cacheControl) == "no-store")
            page = try $0.content.decode(Components.Schemas.StudyOmissionPage.self)
        }
        return try #require(page)
    }

    static func count(_ table: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM \(unsafeRaw: table)").first())
        return try row.decode(column: "count", as: Int.self)
    }

    static func auditCount(_ action: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events WHERE action = \(bind: action)").first())
        return try row.decode(column: "count", as: Int.self)
    }
}


extension Components.Schemas.CollectionOmissionResult {
    var receipt: Components.Schemas.CollectionOmissionReceipt? {
        if case .retained(let receipt) = self { receipt } else { nil }
    }

    var status: Int? {
        if case .refused(let problem) = self { problem.status } else { nil }
    }

    var retryAfter: Int? {
        if case .refused(let problem) = self { problem.retryAfter } else { nil }
    }
}
