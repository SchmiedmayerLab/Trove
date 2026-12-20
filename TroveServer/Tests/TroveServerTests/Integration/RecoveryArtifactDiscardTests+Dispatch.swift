// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryArtifactDiscardTests {
    enum UncertainDeletion: Sendable, Equatable {
        case lostResponse
        case timeout
        case cancelled
    }

    private enum DispatchFailure: Error { case lostResponse, timeout }

    actor DispatchStorage: ObjectStorageProvider {
        let inner = InMemoryObjectStorageProvider()
        private var afterDelete: (@Sendable () async throws -> Void)?
        private var uncertainty: UncertainDeletion?
        private var delayed: String?
        private(set) var deletes = 0

        var quiescent: Bool { delayed == nil }

        func loseNextResponse(_ failure: UncertainDeletion) { uncertainty = failure }

        func completeDelayedDeletion() async throws {
            if let delayed {
                try await inner.delete(key: delayed)
                self.delayed = nil
            }
        }

        func interceptDelete(_ body: @escaping @Sendable () async throws -> Void) { afterDelete = body }

        func upload(body: HTTPBody, key: String, contentType: String) async throws {
            try await inner.upload(body: body, key: key, contentType: contentType)
        }

        func downloadBody(key: String) async throws -> HTTPBody { try await inner.downloadBody(key: key) }
        func keys(prefix: String) async throws -> [String] { try await inner.keys(prefix: prefix) }
        func ensureBucketExists() async throws {}
        func shutdown() async throws {}

        func delete(key: String) async throws {
            deletes += 1
            let failure = uncertainty
            uncertainty = nil
            switch failure {
            case .timeout:
                delayed = key
                throw DispatchFailure.timeout
            case .cancelled:
                delayed = key
                throw CancellationError()
            case .lostResponse:
                try await inner.delete(key: key)
                throw DispatchFailure.lostResponse
            case nil:
                try await inner.delete(key: key)
                try await afterDelete?()
            }
        }
    }

    private struct FixtureAuthority: RecoveryArtifactCleanupAuthority {
        let verify: @Sendable (RecoveryArtifactCleanupDispatch) async throws -> RecoveryArtifactCleanupQuiescence

        func authorizeAndVerifyQuiescence(of dispatch: RecoveryArtifactCleanupDispatch) async throws -> RecoveryArtifactCleanupQuiescence {
            try await verify(dispatch)
        }
    }

    private static func fixtureProof(_ dispatch: RecoveryArtifactCleanupDispatch) throws -> RecoveryArtifactCleanupQuiescence {
        .init(
            dispatch: dispatch,
            operatorActor: .init(issuer: "urn:fixture:independent-authority", subject: "operator"),
            approvalID: UUID(),
            evidenceDigest: try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(dispatch))
        )
    }

    private static func expiredPublication(
        _ study: UUID, team: UUID, now: Date, store: ArtifactStore
    ) async throws -> ArtifactReference {
        try await store.stage(
            Data([1]), purpose: .publication, ownerID: study, scope: .init(studyID: study, groupID: team), now: now.addingTimeInterval(-7200)
        )
    }

    private static func dispatchRuntime(_ gates: RecoveryGateRepository) throws -> RecoveryMembershipRuntime {
        try RecoveryMembershipRuntime(gates: gates, store: JournalTestStore(), epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
            throw RecoveryGateError.invalid
        }
    }

    static func verifyRestartedReconciliation(
        claim: ArtifactStore.JournaledCleanupClaim,
        dispatch: RecoveryArtifactCleanupDispatch,
        provider: DispatchStorage,
        reopened: RecoveryGateRepository
    ) async throws {
        let runtime = try Self.dispatchRuntime(reopened)
        #expect(try await ArtifactStore.pendingJournaledDispatches(runtime: runtime) == [claim.reference.id])
        await #expect(throws: RecoveryGateError.inactive) { try await reopened.transition(.fence) }
        let wrong = try RecoveryArtifactCleanupDispatch(id: UUID(), claim: claim)
        let denied = FixtureAuthority { _ in throw RecoveryGateError.pending }
        let mismatched = FixtureAuthority { _ in try Self.fixtureProof(wrong) }
        await #expect(throws: RecoveryGateError.pending) {
            try await ArtifactStore.reconcileJournaledDispatch(artifactID: claim.reference.id, runtime: runtime, authority: denied)
        }
        await #expect(throws: RecoveryGateError.mismatch) {
            try await ArtifactStore.reconcileJournaledDispatch(artifactID: claim.reference.id, runtime: runtime, authority: mismatched)
        }
        await #expect(throws: RecoveryGateError.inactive) { try await reopened.transition(.fence) }
        let sql = try #require(reopened.database as? any SQLDatabase)
        let approval = try Self.fixtureProof(dispatch)
        let independent = FixtureAuthority { requested in
            guard requested == dispatch, await provider.quiescent, await provider.deletes == 0 else { throw RecoveryGateError.mismatch }
            return approval
        }
        // A changed registry claim cannot be reconciled against the older durable dispatch binding.
        try await sql.raw("""
            UPDATE public.stored_artifacts SET cleanup_after = cleanup_after + INTERVAL '1 second' WHERE id = \(bind: claim.reference.id)
            """)
            .run()
        await #expect(throws: RecoveryGateError.mismatch) {
            try await ArtifactStore.reconcileJournaledDispatch(artifactID: claim.reference.id, runtime: runtime, authority: independent)
        }
        try await sql.raw("""
            UPDATE public.stored_artifacts SET cleanup_after = cleanup_after - INTERVAL '1 second' WHERE id = \(bind: claim.reference.id)
            """)
            .run()
        try await ArtifactStore.reconcileJournaledDispatch(artifactID: claim.reference.id, runtime: runtime, authority: independent)
        #expect(await provider.deletes == 0)
        #expect(try await provider.keys(prefix: claim.reference.key) == [claim.reference.key])
        #expect(try await StoredArtifact.find(claim.reference.id, on: reopened.database)?.lastDeletedAt == nil)
        let version = try #require(try await sql.raw("""
            SELECT target_version FROM public.audit_events WHERE target_id = \(bind: claim.reference.id) AND correlation_id = \(bind: dispatch.id)
                AND action = 'artifact.cleanup.dispatch.reconciled'
            """)
            .first(decodingColumn: "target_version", as: String.self))
        let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(dispatch)).base64EncodedString()
        #expect(version == [digest, approval.evidenceDigest.base64EncodedString(), approval.approvalID.uuidString.lowercased()]
            .joined(separator: ":"))
        #expect(try await ArtifactStore.pendingJournaledDispatches(runtime: runtime).isEmpty)
        try await reopened.transition(.fence)
    }

    @Test
    func staleQueuedClaimCannotDispatchAfterFence() async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let claim = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            try await gates.transition(.fence)
            await #expect(throws: RecoveryGateError.inactive) { try await store.dispatchJournaled(claim, now: now, runtime: runtime) }
            #expect(await provider.deletes == 0)
            #expect(try await provider.keys(prefix: artifact.key) == [artifact.key])
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt == nil)
        }
    }

    @Test
    func supersededClaimCannotDispatchInSameWriter() async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let earlier = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            let later = now.addingTimeInterval(3601)
            let replacement = try #require(try await store.claimJournaled(artifact, now: later, auditContext: .artifactCleanup(), runtime: runtime))
            await #expect(throws: RecoveryGateError.mismatch) { try await store.dispatchJournaled(earlier, now: later, runtime: runtime) }
            #expect(await provider.deletes == 0)
            try await store.dispatchJournaled(replacement, now: later, runtime: runtime)
            #expect(await provider.deletes == 1)
        }
    }

    @Test(arguments: [false, true])
    func writerCannotFenceBetweenDispatchAndSettlement(pendingAncestor: Bool) async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let claim = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            await provider.interceptDelete {
                // This callback runs after synthetic deletion and before settlement. The durable marker must survive the network gap.
                await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.fence) }
                #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt == nil)
                // A pending ancestor admitted in the meantime must still allow exact internal settlement.
                if pendingAncestor { try await fixture.probe(fixture.child).register(on: gates) }
            }
            try await store.dispatchJournaled(claim, now: now, runtime: runtime)
            #expect(await provider.deletes == 1)
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt != nil)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT operation_id FROM public.recovery_operations WHERE cleanup_dispatch_id IS NOT NULL").all().isEmpty)
            if pendingAncestor {
                await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.fence) }
            } else {
                try await gates.transition(.fence)
            }
        }
    }

    @Test
    func settlementRejectsAForcedStaleWriter() async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let claim = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            let sql = try #require(app.db as? any SQLDatabase)
            await provider.interceptDelete {
                // Simulate an inconsistent externally replaced writer in this disposable fixture.
                try await sql.raw("UPDATE public.recovery_environment SET active = false, epoch = 2 WHERE singleton").run()
            }
            await #expect(throws: RecoveryGateError.inactive) { try await store.dispatchJournaled(claim, now: now, runtime: runtime) }
            #expect(await provider.deletes == 1)
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt == nil)
            #expect(try await sql.raw("SELECT operation_id FROM public.recovery_operations WHERE cleanup_dispatch_id IS NOT NULL").all().count == 1)
        }
    }

    @Test
    func lostProcessWithoutCallbackRequiresIndependentExactReconciliation() async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let claim = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            let dispatch = try RecoveryArtifactCleanupDispatch(id: UUID(), claim: claim)
            try await ArtifactStore.beginDispatch(claim, dispatch: dispatch, runtime: runtime)
            // The original application's pools disappear after admission, without ever calling storage.
            try await TestDatabase.withRestartedApplication(app) { restarted in
                try await Self.verifyRestartedReconciliation(
                    claim: claim, dispatch: dispatch, provider: provider, reopened: fixture.repository(for: restarted)
                )
            }
        }
    }

    @Test(arguments: [UncertainDeletion.lostResponse, .timeout, .cancelled])
    func unknownOutcomeCannotClearFenceEvenIfTheObjectIsAbsent(_ failure: UncertainDeletion) async throws {
        let provider = DispatchStorage()
        try await TestApp.withApp(storageProvider: provider) { app, _ in // swiftlint:disable:this closure_body_length
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            let now = Date()
            let artifact = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now, store: store)
            let unrelated = try await Self.expiredPublication(fixture.second, team: fixture.team, now: now, store: store)
            let claim = try #require(try await store.claimJournaled(artifact, now: now, auditContext: .artifactCleanup(), runtime: runtime))
            await provider.loseNextResponse(failure)
            await #expect(throws: (any Error).self) { try await store.dispatchJournaled(claim, now: now, runtime: runtime) }
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt == nil)
            await #expect(throws: RecoveryGateError.inactive) { try await gates.transition(.fence) }
            let later = now.addingTimeInterval(3601)
            await #expect(throws: RecoveryGateError.pending) {
                try await store.claimJournaled(artifact, now: later, auditContext: .artifactCleanup(), runtime: runtime)
            }
            // An unresolved request keeps its own artifact fenced while another scope still completes cleanup.
            let otherClaim = try #require(try await store.claimJournaled(unrelated, now: later, auditContext: .artifactCleanup(), runtime: runtime))
            try await store.dispatchJournaled(otherClaim, now: later, runtime: runtime)
            let denied = FixtureAuthority { _ in throw RecoveryGateError.pending }
            await #expect(throws: RecoveryGateError.pending) {
                try await ArtifactStore.reconcileJournaledDispatch(artifactID: artifact.id, runtime: runtime, authority: denied)
            }
            let independent = FixtureAuthority { dispatch in
                guard try dispatch == RecoveryArtifactCleanupDispatch(id: dispatch.id, claim: claim), await provider.quiescent else {
                    throw RecoveryGateError.pending
                }
                return try Self.fixtureProof(dispatch)
            }
            if failure != .lostResponse {
                await #expect(throws: RecoveryGateError.pending) {
                    try await ArtifactStore.reconcileJournaledDispatch(artifactID: artifact.id, runtime: runtime, authority: independent)
                }
                try await provider.completeDelayedDeletion()
            }
            #expect(try await provider.keys(prefix: artifact.key).isEmpty)
            try await ArtifactStore.reconcileJournaledDispatch(artifactID: artifact.id, runtime: runtime, authority: independent)
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt == nil)
            await #expect(throws: RecoveryGateError.mismatch) { try await store.dispatchJournaled(claim, now: later, runtime: runtime) }
            // Reconciliation requeues the same deletion without inventing success or a new tombstone.
            let retry = try #require(try await store.claimJournaled(artifact, now: later, auditContext: .artifactCleanup(), runtime: runtime))
            #expect(retry.result == claim.result)
            try await store.dispatchJournaled(retry, now: later, runtime: runtime)
            #expect(try await StoredArtifact.find(artifact.id, on: app.db)?.lastDeletedAt != nil)
            try await gates.transition(.fence)
        }
    }

    @Test
    func blockedFirstPagesCannotStarveLaterArtifacts() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = RecoveryGateTests.Fixture()
            let gates = try await fixture.install(on: app)
            let runtime = try Self.dispatchRuntime(gates)
            let storage = app.grove[ObjectStorageService.self]
            let store = ArtifactStore(database: app.db, storage: storage)
            let now = Date()
            for _ in 0..<5 {
                _ = try await Self.expiredPublication(fixture.first, team: fixture.team, now: now.addingTimeInterval(-600), store: store)
            }
            let unrelated = try await Self.expiredPublication(fixture.second, team: fixture.team, now: now, store: store)
            try await fixture.probe(fixture.child).register(on: gates)
            let first = try await store.cleanup(limit: 1, now: now, recovery: .active(runtime))
            #expect(first.deleted == 0 && first.failed == 4)
            // A subsequent sweep resumes beyond the examined page instead of restarting at the blocked head.
            let resumed = try await store.cleanup(limit: 1, now: now, recovery: .active(runtime))
            #expect(resumed.deleted == 1 && resumed.failed == 1)
            #expect(try await StoredArtifact.find(unrelated.id, on: app.db)?.lastDeletedAt != nil)
        }
    }
}
