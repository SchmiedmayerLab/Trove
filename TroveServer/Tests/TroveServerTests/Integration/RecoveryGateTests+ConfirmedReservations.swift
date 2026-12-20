// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryGateTests {
    private static func runtime(_ gates: RecoveryGateRepository, store: JournalTestStore) throws -> RecoveryMembershipRuntime {
        try .init(gates: gates, store: store, epochStarts: [.init(epoch: 1, firstSequence: 1)]) { _, _ in
            throw RecoveryGateError.missingTarget
        }
    }

    @Test
    func staleUnconfirmedSnapshotCannotReplaceAConcurrentWinner() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let runtime = try Self.runtime(gates, store: store)
            let operation = try fixture.operation(team: fixture.team)
            let initial = try await gates.register(operation) { _ in }
            await store.failNextCreate(.beforeWrite)
            await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await runtime.reserve(initial) }
            let stale = try await gates.record(operation.id)
            let proposed = try #require(stale.reservation)
            #expect(stale.attemptQuiesced && stale.winnerDigest == nil)
            let winner = try await runtime.reserve(stale)
            #expect(winner == proposed)
            #expect(try await runtime.reserve(stale) == winner)
            #expect(try await runtime.reserve(initial) == winner)
            let key = fixture.writer.prefix + "reservations/1"
            await store.remove(key: key)
            await #expect(throws: RecoveryJournalError.missingReservation) { try await runtime.reserve(stale) }
            await #expect(throws: RecoveryJournalError.missingReservation) { try await runtime.reserve(initial) }
            #expect(await store.objectCount == 0)
            let other = try fixture.operation(team: fixture.other).reservation(binding: fixture.writer, sequence: 1)
            try await store.inject(key: key, record: other)
            await #expect(throws: RecoveryJournalError.conflictingBytes) { try await runtime.reserve(stale) }
            let pending = try await gates.record(operation.id)
            #expect(pending.attemptQuiesced && pending.reservation == winner && pending.outbox == nil)
            await #expect(throws: RecoveryJournalError.conflictingBytes) { try await runtime.journal.readReservation(at: 1) }
            try await store.inject(key: key, record: winner)
            #expect(try await runtime.reserve(stale) == winner)
            #expect(try await gates.record(operation.id).attemptID == nil)
            #expect(await store.createAttempts == 2)
        }
    }

    @Test
    func inFlightConfirmationExcludesStaleDispatchThenOccupiesTheSlot() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let runtime = try Self.runtime(gates, store: store)
            let operation = try fixture.operation(team: fixture.team)
            let competing = try fixture.operation(team: fixture.other)
            let initial = try await gates.register(operation) { _ in }
            _ = try await gates.register(competing) { _ in }
            let first = try operation.reservation(binding: fixture.writer, sequence: 1)
            let other = try competing.reservation(binding: fixture.writer, sequence: 1)
            let key = fixture.writer.prefix + "reservations/1"
            let decision = try await gates.withExclusiveCandidate(first) { access in
                try #require(access == .createIfAbsent)
                try await store.createIfAbsent(key: key, bytes: RecoveryJournalEncoding.encode(first))
                await #expect(throws: RecoveryGateError.pending) { try await runtime.reserve(initial) }
                await #expect(throws: RecoveryGateError.pending) { try await runtime.journal.reserve(other) }
                try #require(try await runtime.journal.readReservation(at: 1) == first)
                return .confirmed
            }
            #expect(decision == .confirmed)
            await store.remove(key: key)
            await #expect(throws: RecoveryJournalError.missingReservation) { try await runtime.journal.reserve(other) }
            #expect(await store.objectCount == 0)
            try await store.inject(key: key, record: first)
            let observed = try await gates.withExclusiveCandidate(other) { access in
                let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(first))
                try #require(access == .verify(winnerDigest: digest))
                try #require(try await runtime.journal.reserve(first) == .confirmed)
                return .occupied(try #require(try await runtime.journal.readReservation(at: 1)))
            }
            #expect(observed == .occupied(first))
            let occupied = try await gates.record(competing.id)
            let next = try await runtime.reserve(occupied)
            #expect(next.sequence == 2 && next.operationID == competing.id)
            #expect(await store.createAttempts == 2)
        }
    }

    @Test
    func unconfirmedLostReadbackReconcilesBeforeRetriesBecomeReadOnly() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let runtime = try Self.runtime(gates, store: store)
            let operation = try fixture.operation(team: fixture.team)
            let initial = try await gates.register(operation) { _ in }
            await store.failNextCreate(.afterWriteAndReadback)
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await runtime.reserve(initial) }
            let ambiguous = try await gates.record(operation.id)
            let first = try #require(ambiguous.reservation)
            #expect(ambiguous.attemptQuiesced && ambiguous.winnerDigest == nil)
            #expect(try await runtime.reserve(ambiguous) == first)
            #expect(await store.createAttempts == 2)
            let result = try await gates.decide(first) { _ in .unchanged }
            try await runtime.seal(result, reservation: first)
            #expect(try await runtime.journal.reserve(first) == .confirmed)
            #expect(await store.createAttempts == 3)
            #expect(try await gates.record(operation.id).sealed)
        }
    }
}

extension RecoveryGateTests {
    @Test
    func occupiedConfirmationSurvivesAdvancementAndRestart() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let runtime = try Self.runtime(gates, store: store)
            let original = try fixture.operation(team: fixture.team)
            let competitor = try fixture.operation(team: fixture.other)
            let initial = try await gates.register(original) { _ in }
            _ = try await gates.register(competitor) { _ in }
            await store.failNextCreate(.afterWriteAndReadback)
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await runtime.reserve(initial) }
            let stale = try await gates.record(original.id)
            let first = try #require(stale.reservation)
            let competing = try competitor.reservation(binding: fixture.writer, sequence: 1)
            #expect(try await runtime.journal.reserve(competing) == .occupied(first))
            let second = try await runtime.reserve(gates.record(competitor.id))
            try #require(second.sequence == 2 && second.operationID == competitor.id)
            #expect(try await gates.record(original.id).winnerDigest == nil)
            #expect(await store.createAttempts == 3)
            try await TestDatabase.withRestartedApplication(app) { restarted in
                let reopened = try Self.runtime(fixture.repository(for: restarted), store: store)
                let key = fixture.writer.prefix + "reservations/1"
                await store.remove(key: key)
                await #expect(throws: RecoveryJournalError.missingReservation) { try await reopened.reserve(initial) }
                try await Self.checkHistory(reopened, stale: stale, second: second, store: store, fixture: fixture)
                try await store.inject(key: key, record: first)
                #expect(try await reopened.reserve(stale) == first)
                #expect(try await reopened.journal.reserve(second) == .confirmed)
                #expect(await store.createAttempts == 3)
            }
        }
    }

    @Test
    func missingOrSubstitutedWinnerRefusesAdvancementBeforeChangingCandidate() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let journal = try Self.runtime(gates, store: store).journal
            let operation = try fixture.operation(team: fixture.team)
            _ = try await gates.register(operation) { _ in }
            let proposed = try operation.reservation(binding: fixture.writer, sequence: 1)
            let next = try operation.reservation(binding: fixture.writer, sequence: 2)
            let winner = try fixture.operation(team: fixture.other).reservation(binding: fixture.writer, sequence: 1)
            let key = fixture.writer.prefix + "reservations/1"
            try await store.inject(key: key, record: winner)
            #expect(try await journal.reserve(proposed) == .occupied(winner))
            await store.remove(key: key)
            await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.reserve(next) }
            let substitute = try fixture.operation(team: fixture.other).reservation(binding: fixture.writer, sequence: 1)
            try await store.inject(key: key, record: substitute)
            await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(next) }
            let unchanged = try await gates.record(operation.id)
            #expect(unchanged.reservation == proposed && unchanged.attemptID == nil)
            #expect(await store.createAttempts == 1)
            try await store.inject(key: key, record: winner)
            #expect(try await journal.reserve(next) == .confirmed)
            #expect(await store.createAttempts == 2)
        }
    }

    @Test
    func failedOccupiedVerificationRequiresReconciliationBeforeAdvancement() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = Fixture()
            let gates = try await fixture.install(on: app)
            let store = JournalTestStore()
            let journal = try Self.runtime(gates, store: store).journal
            let operation = try fixture.operation(team: fixture.team)
            _ = try await gates.register(operation) { _ in }
            let proposed = try operation.reservation(binding: fixture.writer, sequence: 1)
            let next = try operation.reservation(binding: fixture.writer, sequence: 2)
            let winner = try fixture.operation(team: fixture.other).reservation(binding: fixture.writer, sequence: 1)
            let key = fixture.writer.prefix + "reservations/1"
            try await store.inject(key: key, record: winner)
            #expect(try await journal.reserve(proposed) == .occupied(winner))
            await store.remove(key: key)
            await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.reserve(proposed) }
            try await store.inject(key: key, record: proposed)
            await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(proposed) }
            let failed = try await gates.record(operation.id)
            try #require(failed.attemptQuiesced && failed.attemptID != nil && failed.reservation == proposed)
            let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner))
            #expect(failed.winnerDigest == digest)
            try await store.inject(key: key, record: winner)
            await #expect(throws: RecoveryGateError.mismatch) { try await journal.reserve(next) }
            #expect(try await gates.record(operation.id) == failed)
            #expect(await store.createAttempts == 1)
            #expect(try await journal.readReservation(at: 2) == nil)
            #expect(try await journal.reserve(proposed) == .occupied(winner))
            #expect(try await gates.record(operation.id).attemptID == nil)
            #expect(await store.createAttempts == 1)
            #expect(try await journal.reserve(next) == .confirmed)
            #expect(await store.createAttempts == 2)
        }
    }

    @Test
    func runtimeCannotReadOrAlterWinnerHistory() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT SELECT (digest) ON recovery_reservation_winners TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("REVOKE SELECT (digest) ON recovery_reservation_winners FROM \(ident: fixture.role)").run()
            try await fixture.admin.raw("ALTER TABLE recovery_reservation_winners DISABLE TRIGGER recovery_winner_no_mutation").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE recovery_reservation_winners ENABLE ALWAYS TRIGGER recovery_winner_no_mutation").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }
}

extension RecoveryGateTests {
    private static func checkHistory(
        _ runtime: RecoveryMembershipRuntime,
        stale: RecoveryGateRecord,
        second: RecoveryJournalReservation,
        store: JournalTestStore,
        fixture: Fixture
    ) async throws {
        let journal = runtime.journal
        await #expect(throws: RecoveryJournalError.missingReservation) { try await runtime.reserve(stale) }
        await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.reserve(second) }
        await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.readReservation(at: 2) }
        let other = try fixture.operation(team: fixture.team).reservation(binding: fixture.writer, sequence: 1)
        try await store.inject(key: fixture.writer.prefix + "reservations/1", record: other)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await runtime.reserve(stale) }
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(second) }
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.readReservation(at: 2) }
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.history(minimumTip: 2) }
        #expect(await store.createAttempts == 3)
    }
}
