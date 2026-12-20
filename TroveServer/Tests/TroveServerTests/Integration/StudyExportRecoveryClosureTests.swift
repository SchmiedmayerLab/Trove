// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor


struct StudyExportRecoveryClosureTests {
    typealias Closure = StudyExportRecoveryClosure
    enum OwnershipCase: Sendable, Equatable {
        case valid, foreignStudy, wrongSealedOwner, missingSealedOwners, outsideSelection, selectedWithoutMember
    }

    enum RelationCase: CaseIterable, Sendable {
        case rowSecurity, forcedRowSecurity, unlogged, inheritedParent, inheritedChild, view
    }

    static let standard = Closure.Limits(
        maximumJobs: 5, maximumObjects: 100, maximumStoredBytes: 10_000, maximumLedgerRows: 100_000, maximumSnapshotMilliseconds: 120_000
    )

    private static func limits(
        maximumJobs: Int = 5,
        maximumObjects: Int = 100,
        maximumStoredBytes: UInt64 = 10_000,
        maximumLedgerRows: Int = 100_000,
        maximumSnapshotMilliseconds: Int = 120_000
    ) -> Closure.Limits {
        .init(
            maximumJobs: maximumJobs,
            maximumObjects: maximumObjects,
            maximumStoredBytes: maximumStoredBytes,
            maximumLedgerRows: maximumLedgerRows,
            maximumSnapshotMilliseconds: maximumSnapshotMilliseconds
        )
    }

    static func capture(on database: any Database) async throws -> ExportMembership.Header {
        let group = try await GroupFixtures.createGroup(on: database, name: "Recovery export \(UUID())")
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId())
        let header = ExportMembership.Header(
            studyID: try study.requireId(),
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: ExportScope.full,
            subjectOwners: nil
        )
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            let capture = try await StudyExportCaptureStore(sql: sql).begin(header)
            try await capture.seal(request: UUID())
        }
        return header
    }

    private static func populatedCapture(_ variant: OwnershipCase, on app: Application) async throws -> ExportMembership.Header {
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        let omission = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]], start: Date())
        let retained = try await CollectionOmissionTests.submit([omission], fixture: fixture, on: app)
        let receivedAt = try #require(retained.first?.receipt?.receivedAt)
        let capturedAt = try TaskOccurrenceStore.microseconds(receivedAt.addingTimeInterval(1))
        let sql = try #require(app.db as? any SQLDatabase)
        let source = ExportMembership.Header(
            studyID: fixture.studyIDs[0], id: UUID(), projectionSeed: UUID(), capturedAt: capturedAt, versions: .current, scope: ExportScope.full
        )
        let watermark = try await StudyExportCaptureStore(sql: sql).omissionWatermark(studyID: source.studyID)
        let omissions = try await StudyExportOmissionCounts.page(source, scope: ExportScope(nil), through: watermark, after: nil, on: sql)
        try #require(!omissions.isEmpty)
        let index = variant == .foreignStudy ? 1 : 0
        var selection = ExportScope.full
        selection.subjectIds = variant == .outsideSelection ? [] : [fixture.enrollmentIDs[index].uuidString]
        let scope = try ExportScope(selection)
        var header = ExportMembership.Header(
            studyID: fixture.studyIDs[index],
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: capturedAt,
            versions: .current,
            scope: scope.value,
            subjectOwners: try await scope.sealSubjectOwners(studyID: fixture.studyIDs[index], on: sql)
        )
        if variant == .wrongSealedOwner {
            header.subjectOwners = [.init(enrollmentID: fixture.enrollmentIDs[index], participantID: UUID())]
        } else if variant == .missingSealedOwners {
            header.subjectOwners = nil
        }
        let sealed = header
        try await app.db.transaction { transaction in
            let txSQL = try #require(transaction as? any SQLDatabase)
            var writer = try await StudyExportCaptureStore(sql: txSQL).begin(sealed)
            if variant != .selectedWithoutMember { try await writer.appendOmissionEvidence(omissions) }
            try await writer.seal(request: UUID())
        }
        return sealed
    }

    static func publish(
        _ header: ExportMembership.Header, provider: ArchiveTestStorage, on database: any Database, wrongScope: Bool = false
    ) async throws -> StudyExportArchiveStorage.Descriptor {
        let sql = try #require(database as? any SQLDatabase)
        let execution = StudyExportExecution(sql: sql)
        try await execution.enqueue(header.id)
        let lease = try #require(try await execution.claim(header.id))
        let storage = ObjectStorageService(provider: provider)
        let sink = try StudyExportArchiveSink(storage: storage, jobID: wrongScope ? UUID() : header.id, attemptID: lease.attemptID, segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let descriptor = try await sink.finish()
        var manifest = header.manifest(outputCount: 0)
        manifest.status = .ready
        manifest.preparation = nil
        manifest.recordCount = 0
        manifest.byteCount = Int(descriptor.byteCount)
        manifest.sha256 = descriptor.contentSHA256
        let summary = try JSONEncoder().encode(manifest)
        let content = try JSONEncoder().encode(descriptor)
        try await database.transaction { transaction in
            let transactionSQL = try #require(transaction as? any SQLDatabase)
            try await StudyExportExecutionTests.insertBuild(lease, on: transactionSQL)
            let row = try await transactionSQL.raw("""
                INSERT INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
                VALUES (\(bind: header.id), \(bind: lease.attemptID), \(bind: summary), 0, \(bind: content)) RETURNING id
                """)
                .first()
            try #require(row != nil)
        }
        await provider.selectRecoveryArchive(
            studyID: header.studyID, scope: .init(jobID: header.id, attemptID: lease.attemptID), storedScope: descriptor.scope
        )
        return descriptor
    }

    private static func configurePostgres(_ sql: any SQLDatabase, limits: Closure.Limits) async throws {
        try await sql.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY").run()
        try await sql.raw("SET LOCAL search_path = pg_catalog, public").run()
        try await sql.raw("SET LOCAL row_security = off").run()
        try await sql.raw("SET LOCAL statement_timeout = \(literal: min(60_000, limits.maximumSnapshotMilliseconds))").run()
        try await sql.raw("SET LOCAL lock_timeout = \(literal: min(15_000, limits.maximumSnapshotMilliseconds))").run()
        try await sql.raw("SET LOCAL transaction_timeout = \(literal: limits.maximumSnapshotMilliseconds)").run()
    }

    private static func verifySnapshot(
        on database: any Database, provider: ArchiveTestStorage, limits: Closure.Limits, inventory: [Closure.VersionInventory]
    ) async throws -> [Closure.ExportEvidence] {
        let reader = RecoveryExportVersionReader(fetch: { try await provider.fetchRecoveryVersion($0) })
        return try await Closure.verify(
            on: database, target: ArchiveTestStorage.recoveryTarget, inventory: inventory, reader: reader, limits: limits
        )
    }

    private static func verify(
        on database: any Database, provider: ArchiveTestStorage, limits: Closure.Limits
    ) async throws -> [Closure.ExportEvidence] {
        let inventory = await provider.recoveryInventory
        return try await verify(on: database, provider: provider, limits: limits, inventory: inventory)
    }

    static func verify(
        on database: any Database, provider: ArchiveTestStorage, limits: Closure.Limits, inventory: [Closure.VersionInventory]
    ) async throws -> [Closure.ExportEvidence] {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            if sql.dialect.name == "postgresql" {
                try await configurePostgres(sql, limits: limits)
                return try await verifySnapshot(on: transaction, provider: provider, limits: limits, inventory: inventory)
            }
            let previous = try #require(try await sql.raw("PRAGMA busy_timeout").first())
            let timeout = try previous.decode(column: "timeout", as: Int.self)
            try await sql.raw("PRAGMA busy_timeout = 0").run()
            try await sql.raw("PRAGMA query_only = ON").run()
            do {
                let result = try await verifySnapshot(on: transaction, provider: provider, limits: limits, inventory: inventory)
                try await sql.raw("PRAGMA query_only = OFF").run()
                try await sql.raw("PRAGMA busy_timeout = \(literal: timeout)").run()
                return result
            } catch {
                try await sql.raw("PRAGMA query_only = OFF").run()
                try await sql.raw("PRAGMA busy_timeout = \(literal: timeout)").run()
                throw error
            }
        }
    }

    private static func expectExactObjects(
        _ evidence: Closure.ExportEvidence, bindings: Closure.VersionInventory, expected: [StudyExportArchiveStorage.ObjectEvidence]
    ) {
        let observed = evidence.objects.map { object in
            StudyExportArchiveStorage.ObjectEvidence(
                key: object.logicalKey, byteCount: object.byteCount, sha256: object.sha256.map { String(format: "%02x", $0) }.joined()
            )
        }
        #expect(observed == expected.filter { $0.key.hasPrefix(bindings.scope.prefix + "/") })
        #expect(evidence.objects.map(\.versionID) == bindings.objects.map(\.versionID))
        #expect(evidence.objects.map(\.key) == bindings.objects.map(\.key))
        #expect(evidence.objects.allSatisfy {
            $0.target.bucket == ArchiveTestStorage.recoveryTarget.bucket && $0.target.expectedOwner == ArchiveTestStorage.recoveryTarget.expectedOwner
        })
    }

    @Test
    func enumeratesExactReadyJobsAndAccountsForTheTotalBudget() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let first = try await Self.capture(on: app.db)
            let second = try await Self.capture(on: app.db)
            let firstArchive = try await Self.publish(first, provider: provider, on: app.db)
            let secondArchive = try await Self.publish(second, provider: provider, on: app.db)
            _ = try await Self.capture(on: app.db) // A sealed capture with no execution is still pending.
            let expected = await provider.evidence
            let selected = await provider.recoveryInventory
            let byteCount = UInt64(expected.reduce(0) { $0 + $1.byteCount })
            let exact = Self.limits(maximumJobs: 2, maximumObjects: expected.count, maximumStoredBytes: byteCount)
            let result = try await Self.verify(on: app.db, provider: provider, limits: exact)
            #expect(result.count == 2)
            for descriptor in [firstArchive, secondArchive] {
                let evidence = try #require(result.first { $0.jobID == descriptor.scope.jobID })
                let header = descriptor.scope.jobID == first.id ? first : second
                #expect(evidence.studyID == header.studyID)
                #expect(evidence.attemptID == descriptor.scope.attemptID)
                #expect(evidence.scopeDigest == (try ExportScope.auditVersion(header.scope)))
                #expect(evidence.archiveByteCount == descriptor.byteCount)
                #expect(evidence.archiveSHA256 == descriptor.contentSHA256)
                #expect(evidence.segmentSize == descriptor.segmentSize)
                let bindings = try #require(selected.first { $0.scope == descriptor.scope })
                Self.expectExactObjects(evidence, bindings: bindings, expected: expected)
            }
            #expect(await provider.downloads.sorted() == expected.map(\.key))
            for limits in [
                Self.limits(maximumJobs: 1, maximumObjects: expected.count, maximumStoredBytes: byteCount),
                Self.limits(maximumJobs: 2, maximumObjects: expected.count - 1, maximumStoredBytes: byteCount),
                Self.limits(maximumJobs: 2, maximumObjects: expected.count, maximumStoredBytes: byteCount - 1)
            ] {
                await #expect(throws: (any Error).self) { _ = try await Self.verify(on: app.db, provider: provider, limits: limits) }
            }
        }
    }
}


extension StudyExportRecoveryClosureTests {
    @Test
    func incompleteAttemptRefusesClosureBeforeReadingAnyObjects() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let completed = try await Self.capture(on: app.db)
            _ = try await Self.publish(completed, provider: provider, on: app.db)
            let pending = try await Self.capture(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let execution = StudyExportExecution(sql: sql)
            try await execution.enqueue(pending.id)
            let attempt = try #require(try await execution.claim(pending.id))
            await #expect(throws: Closure.Failure.unresolvedExportState) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
            try await execution.release(attempt)
            await #expect(throws: Closure.Failure.unresolvedExportState) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func wrongDescriptorScopeOrMissingCaptureRefusesCompletedRecord() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db, wrongScope: true)
            await #expect(throws: (any Error).self) { _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard) }
            #expect(await provider.downloads.isEmpty)
        }
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await StudyExportExecutionTests.createJob(on: app.db, sql: sql)
            let attempt = try #require(try await StudyExportExecution(sql: sql).claim(job))
            try await StudyExportExecutionTests.sealEmpty(attempt, on: app.db)
            await #expect(throws: Closure.Failure.unresolvedExportState) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func missingArchiveObjectAndUnfencedDatabaseCannotProduceClosure() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            let descriptor = try await Self.publish(header, provider: provider, on: app.db)
            await #expect(throws: Closure.Failure.snapshotRequired) {
                _ = try await Self.verifySnapshot(on: app.db, provider: provider, limits: Self.standard, inventory: provider.recoveryInventory)
            }
            #expect(await provider.downloads.isEmpty)
            await provider.replace(descriptor.scope.segmentKey(1), with: nil)
            await #expect(throws: RecoveryExportVersionReader.Failure.objectUnavailable) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
        }
    }
}


extension StudyExportRecoveryClosureTests {
    @Test
    func verifiesPopulatedHistoricalOwnersEvenAfterWithdrawal() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.populatedCapture(.valid, on: app)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            let owner = try #require(header.subjectOwners?.first)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE enrollments SET withdrawn_at = \(bind: header.capturedAt.addingTimeInterval(1)) WHERE id = \(bind: owner.enrollmentID)").run()
            let result = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            #expect(result.count == 1)
            // One ready capture contributes six ledger roots plus the admitted member.
            await #expect(throws: Closure.Failure.budgetExceeded) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.limits(maximumLedgerRows: 6))
            }
        }
    }

    @Test(arguments: [OwnershipCase.foreignStudy, .wrongSealedOwner, .missingSealedOwners, .outsideSelection])
    func refusesInvalidSealedOrCapturedOwnership(variant: OwnershipCase) async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.populatedCapture(variant, on: app)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            await #expect(throws: Closure.Failure.invalidOwnership) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func explicitOwnerWithoutCapturedMembersStillBindsEnrollment() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.populatedCapture(.selectedWithoutMember, on: app)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            #expect(try await Self.verify(on: app.db, provider: provider, limits: Self.standard).count == 1)
            // Pending captures count toward the whole-ledger budget even without ready files.
            _ = try await Self.capture(on: app.db)
            await #expect(throws: Closure.Failure.budgetExceeded) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.limits(maximumLedgerRows: 6))
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func postgresRefusesFilteredShadowedAndUnboundedSnapshots() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            for setting: SQLQueryString in [
                "SET LOCAL row_security = on", "SET LOCAL search_path = public, pg_catalog", "SET LOCAL search_path = public",
                "SET LOCAL statement_timeout = 0",
                "SET LOCAL lock_timeout = 0", "SET LOCAL transaction_timeout = 0", "SET LOCAL statement_timeout = 60001",
                "SET LOCAL lock_timeout = 15001", "SET LOCAL transaction_timeout = 120001"
            ] {
                try await app.db.transaction { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await Self.configurePostgres(sql, limits: Self.standard)
                    try await sql.raw(setting).run()
                    await #expect(throws: Closure.Failure.snapshotRequired) {
                        _ = try await Self.verifySnapshot(
                            on: transaction, provider: provider, limits: Self.standard, inventory: provider.recoveryInventory
                        )
                    }
                }
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func sharedSnapshotGuardPreservesCallerSpecificLimitsAndSearchPath() async throws {
        try await TestApp.withApp { app, _ in
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await Self.configurePostgres(sql, limits: Self.standard)
                _ = try await RecoveryReadSnapshot.exportSQL(on: transaction, maximumSnapshotMilliseconds: 120_000)
                await #expect(throws: RecoveryReadSnapshot.Failure.self) {
                    _ = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings])
                }
                try await sql.raw("SET LOCAL statement_timeout = 15000").run()
                try await sql.raw("SET LOCAL lock_timeout = 2000").run()
                try await sql.raw("SET LOCAL transaction_timeout = 30000").run()
                _ = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings])
                _ = try await RecoveryReadSnapshot.exportSQL(on: transaction, maximumSnapshotMilliseconds: 120_000)
                // The key guard uses the effective catalog-first order. Export
                // verification additionally requires that order explicitly.
                try await sql.raw("SET LOCAL search_path = public").run()
                _ = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings])
                await #expect(throws: RecoveryReadSnapshot.Failure.self) {
                    _ = try await RecoveryReadSnapshot.exportSQL(on: transaction, maximumSnapshotMilliseconds: 120_000)
                }
            }
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await Self.configurePostgres(sql, limits: Self.standard)
                try await sql.raw("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE READ ONLY").run()
                try await sql.raw("SET LOCAL statement_timeout = 15000").run()
                try await sql.raw("SET LOCAL lock_timeout = 2000").run()
                try await sql.raw("SET LOCAL transaction_timeout = 30000").run()
                _ = try await RecoveryReadSnapshot.exportSQL(on: transaction, maximumSnapshotMilliseconds: 120_000)
                await #expect(throws: RecoveryReadSnapshot.Failure.self) {
                    _ = try await RecoveryReadSnapshot.sql(on: transaction, tables: [.sourceBindings])
                }
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil), arguments: RelationCase.allCases)
    func postgresRefusesDubiousRelations(variant: RelationCase) async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            // Every case owns a separate synthetic database.
            switch variant {
            case .rowSecurity:
                try await sql.raw("ALTER TABLE public.study_export_files ENABLE ROW LEVEL SECURITY").run()
            case .forcedRowSecurity:
                try await sql.raw("ALTER TABLE public.study_export_files FORCE ROW LEVEL SECURITY").run()
            case .unlogged:
                try await sql.raw("ALTER TABLE public.study_export_attempts SET UNLOGGED").run()
            case .inheritedParent:
                try await sql.raw("CREATE TABLE public.fixture_export_child () INHERITS (public.study_export_files)").run()
            case .inheritedChild:
                try await sql.raw("CREATE TABLE public.fixture_export_parent (job_id uuid NOT NULL)").run()
                try await sql.raw("ALTER TABLE public.study_export_attempts INHERIT public.fixture_export_parent").run()
            case .view:
                try await sql.raw("ALTER TABLE public.study_export_files RENAME TO fixture_original_exports").run()
                try await sql.raw("CREATE VIEW public.study_export_files AS SELECT * FROM public.fixture_original_exports WHERE false").run()
            }
            await #expect(throws: Closure.Failure.snapshotRequired) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard)
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil))
    func snapshotDeadlineRefusesSlowReadback() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            await provider.delayReads(by: .seconds(2))
            await #expect(throws: Closure.Failure.snapshotExpired) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.limits(maximumSnapshotMilliseconds: 250))
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil))
    func sqliteRefusesTemporaryRelationShadowing() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("CREATE TEMP TABLE study_export_files (id TEXT)").run()
                try await sql.raw("PRAGMA query_only = ON").run()
                await #expect(throws: Closure.Failure.snapshotRequired) {
                    _ = try await Self.verifySnapshot(
                        on: transaction, provider: provider, limits: Self.standard, inventory: provider.recoveryInventory
                    )
                }
                try await sql.raw("PRAGMA query_only = OFF").run()
                try await sql.raw("DROP TABLE temp.study_export_files").run()
            }
            #expect(await provider.downloads.isEmpty)
        }
    }
}
