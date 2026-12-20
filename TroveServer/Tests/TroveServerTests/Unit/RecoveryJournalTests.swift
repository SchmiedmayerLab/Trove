//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer


actor JournalTestStore: RecoveryJournalStore, RecoveryReservationAuthority {
    enum Failure: Error, Equatable {
        case alreadyExists
        case beforeWrite
        case afterWrite
        case afterWriteAndReadback
    }

    private struct Candidate {
        let reservation: RecoveryJournalReservation
        var decision: RecoveryJournal.ReservationDecision?
    }

    private var objects: [String: Data] = [:]
    private var candidates: [String: Candidate] = [:]
    private var activeOperations = Set<String>()
    private var nextFailure: Failure?
    private var failReadback = false
    private var listingAddition: (key: String, bytes: Data)?
    private var omittedKey: String?

    var objectCount: Int { objects.count }

    func withExclusiveCandidate(
        _ reservation: RecoveryJournalReservation,
        attempt: @Sendable () async throws -> RecoveryJournal.ReservationDecision
    ) async throws -> RecoveryJournal.ReservationDecision {
        let key = reservation.binding.prefix + reservation.operationID.uuidString
        guard activeOperations.insert(key).inserted else { throw RecoveryJournalError.conflictingBytes }
        defer { activeOperations.remove(key) }
        if let previous = candidates[key], previous.reservation != reservation {
            guard case .occupied = previous.decision,
                  previous.reservation.sequence < UInt64.max, previous.reservation.sequence + 1 == reservation.sequence,
                  previous.reservation.binding == reservation.binding, previous.reservation.scopes == reservation.scopes,
                  previous.reservation.operation == reservation.operation else { throw RecoveryJournalError.conflictingBytes }
            candidates[key] = .init(reservation: reservation, decision: nil)
        } else if candidates[key] == nil {
            candidates[key] = .init(reservation: reservation, decision: nil)
        }
        let decision = try await attempt()
        if let previous = candidates[key]?.decision, previous != decision {
            throw RecoveryJournalError.conflictingBytes
        }
        candidates[key]?.decision = decision
        return decision
    }

    func failNextCreate(_ failure: Failure) {
        nextFailure = failure
    }

    func createIfAbsent(key: String, bytes: Data) throws {
        let failure = nextFailure
        nextFailure = nil
        if failure == .beforeWrite { throw Failure.beforeWrite }
        guard objects[key] == nil else { throw Failure.alreadyExists }
        objects[key] = bytes
        if let failure {
            failReadback = failure == .afterWriteAndReadback
            throw failure
        }
    }

    func read(key: String) throws -> Data? {
        if failReadback {
            failReadback = false
            throw Failure.afterWriteAndReadback
        }
        return objects[key]
    }

    func keys(prefix: String) -> [String] {
        let keys = objects.keys.filter { $0.hasPrefix(prefix) && $0 != omittedKey }.sorted()
        if let addition = listingAddition {
            objects[addition.key] = addition.bytes
            listingAddition = nil
        }
        return keys
    }

    func inject(key: String, record: some Encodable & Sendable) throws {
        try inject(key: key, bytes: RecoveryJournalEncoding.encode(record))
    }

    func inject(key: String, bytes: Data) {
        objects[key] = bytes
    }

    func remove(key: String) {
        objects.removeValue(forKey: key)
    }

    func addAfterNextListing(key: String, bytes: Data) {
        listingAddition = (key, bytes)
    }

    func omitFromListing(_ key: String?) {
        omittedKey = key
    }
}


struct RecoveryJournalTests {
    private let binding = RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: UUID(), writerEpoch: 1)
    private let team = UUID()
    private let membership = UUID()
    private let principal = UUID()

    private func journal(_ store: JournalTestStore, limits: RecoveryJournalLimits = .standard) throws -> RecoveryJournal {
        try RecoveryJournal(
            store: store, reservationAuthority: store, binding: binding, epochStarts: [.init(epoch: 1, firstSequence: 1)], limits: limits
        )
    }

    private func reservation(
        at sequence: UInt64,
        operationID: UUID = UUID(),
        action: RecoveryMembershipOperation.Action = .remove,
        teamID: UUID? = nil,
        binding otherBinding: RecoveryJournalBinding? = nil
    ) throws -> RecoveryJournalReservation {
        let teamID = teamID ?? team
        return try .init(
            binding: otherBinding ?? binding,
            sequence: sequence,
            operationID: operationID,
            scopes: .init(read: [], write: [.team(teamID)]),
            operation: .init(
                action: action,
                teamID: teamID,
                membershipID: membership,
                principalID: principal,
                predecessorRole: .admin,
                predecessorVersion: 4
            )
        )
    }

    @Test
    func exactRetriesAndConflictingBytes() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let reservation = try reservation(at: 1)
        #expect(try await journal.reserve(reservation) == .confirmed)
        #expect(try await journal.reserve(reservation) == .confirmed)
        #expect(try await journal.readReservation(at: 1) == reservation)

        let changed = try self.reservation(at: 1, operationID: reservation.operationID, action: .demoteAdministrator)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(changed) }
        let moved = try self.reservation(at: 2, operationID: reservation.operationID)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(moved) }

        let result = try RecoveryJournalResult(reservation: reservation, outcome: .unchanged)
        let conflicting = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
        try await journal.seal(result, for: reservation)
        try await journal.seal(result, for: reservation)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.seal(conflicting, for: reservation) }
        #expect(try await journal.readResult(for: reservation) == result)
        #expect(await store.objectCount == 2)
    }

    @Test
    func nonAdjacentDuplicateCannotCreateAnotherReservation() async throws {
        let store = JournalTestStore()
        let original = try journal(store)
        let first = try reservation(at: 1)
        let second = try reservation(at: 2)
        #expect(try await original.reserve(first) == .confirmed)
        try await original.seal(.init(reservation: first, outcome: .unchanged), for: first)
        #expect(try await original.reserve(second) == .confirmed)
        // A new journal instance still uses the existing durable operation bindings.
        let restarted = try journal(store)
        let duplicate = try reservation(at: 3, operationID: first.operationID)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await restarted.reserve(duplicate) }
        #expect(try await restarted.readReservation(at: 3) == nil)
        #expect(await store.objectCount == 3)
        #expect(try await restarted.history(minimumTip: 2).tip == 2)
    }

    @Test
    func competingWritersObserveOnlyOneWinner() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        let second = try reservation(at: 1, teamID: UUID())
        async let firstAttempt = journal.reserve(first)
        async let secondAttempt = journal.reserve(second)
        let (left, right) = try await (firstAttempt, secondAttempt)
        #expect((left == .confirmed && right == .occupied(first)) || (right == .confirmed && left == .occupied(second)))
        #expect(await store.objectCount == 1)
        let winner = try #require(try await journal.readReservation(at: 1))
        let loser = winner == first ? second : first
        let next = try RecoveryJournalReservation(
            binding: binding, sequence: 2, operationID: loser.operationID, scopes: loser.scopes, operation: loser.operation
        )
        #expect(try await journal.reserve(next) == .confirmed)
        #expect(try await journal.history(minimumTip: 2).pending == [1, 2])
    }

    @Test
    func lostResponsesAndUnconfirmedWritesRetryAtTheSameKey() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let reservation = try reservation(at: 1)
        await store.failNextCreate(.beforeWrite)
        await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await journal.reserve(reservation) }
        #expect(await store.objectCount == 0)
        let moved = try self.reservation(at: 2, operationID: reservation.operationID)
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.reserve(moved) }
        let later = try self.reservation(at: 2)
        await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.reserve(later) }

        await store.failNextCreate(.afterWrite)
        #expect(try await journal.reserve(reservation) == .confirmed)
        #expect(try await journal.reserve(reservation) == .confirmed)
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
        await store.failNextCreate(.afterWrite)
        try await journal.seal(result, for: reservation)
        #expect(try await journal.readResult(for: reservation) == result)

        await store.failNextCreate(.afterWriteAndReadback)
        await #expect(throws: RecoveryJournalError.storageUnavailable) { try await journal.reserve(later) }
        #expect(try await journal.reserve(later) == .confirmed)
        #expect(await store.objectCount == 3)
    }

    @Test
    func disjointLaterResultSealsWhileEarlierSlotIsPending() async throws {
        let journal = try journal(JournalTestStore())
        let first = try reservation(at: 1)
        let second = try reservation(at: 2, teamID: UUID())
        _ = try await journal.reserve(first)
        _ = try await journal.reserve(second)
        let secondResult = try RecoveryJournalResult(reservation: second, outcome: .unchanged)
        try await journal.seal(secondResult, for: second)
        let incomplete = try await journal.history(minimumTip: 2)
        #expect(incomplete.tip == 2)
        #expect(incomplete.sealedPrefix == 0)
        #expect(incomplete.pending == [1])
        #expect(incomplete.entries.last?.result == secondResult)
        try await journal.seal(.init(reservation: first, outcome: .rejected), for: first)
        let complete = try await journal.history(minimumTip: 2)
        #expect(complete.pending.isEmpty)
        #expect(complete.sealedPrefix == 2)
    }

    @Test
    func resultRequiresReservationAndConcurrentResultsCannotOverwrite() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let reservation = try reservation(at: 1)
        let first = try RecoveryJournalResult(reservation: reservation, outcome: .unchanged)
        let second = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
        await #expect(throws: RecoveryJournalError.missingReservation) { try await journal.seal(first, for: reservation) }
        #expect(await store.objectCount == 0)
        _ = try await journal.reserve(reservation)
        async let firstAttempt = (try? await journal.seal(first, for: reservation)) != nil
        async let secondAttempt = (try? await journal.seal(second, for: reservation)) != nil
        let (left, right) = await (firstAttempt, secondAttempt)
        #expect(left != right)
        let winner = try #require(try await journal.readResult(for: reservation))
        let loser = winner == first ? second : first
        await #expect(throws: RecoveryJournalError.conflictingBytes) { try await journal.seal(loser, for: reservation) }
        #expect(try await journal.readResult(for: reservation) == winner)
        #expect(await store.objectCount == 2)
    }

    @Test
    func recoveryRejectsGapsOrphansAndTruncatedTail() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        let second = try reservation(at: 2)
        _ = try await journal.reserve(first)
        await #expect(throws: RecoveryJournalError.incompleteHistory) { try await journal.history(minimumTip: 2) }
        try await store.inject(key: binding.prefix + "results/2", record: RecoveryJournalResult(reservation: second, outcome: .unchanged))
        await #expect(throws: RecoveryJournalError.incompleteHistory) { try await journal.history(minimumTip: 1) }
        try await store.inject(key: binding.prefix + "reservations/2", record: second)
        await store.remove(key: binding.prefix + "reservations/1")
        await #expect(throws: RecoveryJournalError.incompleteHistory) { try await journal.history(minimumTip: 0) }
    }

    @Test
    func recoveryRejectsNoncanonicalBytesAndInvalidBindings() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        let key = binding.prefix + "reservations/1"
        let wrongBindings = [
            RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: binding.datasetGeneration, writerEpoch: 1),
            RecoveryJournalBinding(environmentID: binding.environmentID, datasetGeneration: UUID(), writerEpoch: 1),
            RecoveryJournalBinding(environmentID: binding.environmentID, datasetGeneration: binding.datasetGeneration, writerEpoch: 2)
        ]
        for wrongBinding in wrongBindings {
            let wrong = try reservation(at: 1, binding: wrongBinding)
            await #expect(throws: RecoveryJournalError.wrongBinding) { try await journal.reserve(wrong) }
            try await store.inject(key: key, record: wrong)
            await #expect(throws: RecoveryJournalError.wrongBinding) { try await journal.history(minimumTip: 1) }
        }
        let bytes = try RecoveryJournalEncoding.encode(first)
        await store.inject(key: key, bytes: bytes + Data([0x20]))
        await #expect(throws: RecoveryJournalError.invalidRecord) { try await journal.history(minimumTip: 1) }
        let unknownVersion = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
        await store.inject(key: key, bytes: Data(unknownVersion.utf8))
        await #expect(throws: RecoveryJournalError.invalidRecord) { try await journal.history(minimumTip: 1) }
        try await store.inject(key: key, record: first)
        let wrongReservation = try reservation(at: 1, action: .demoteAdministrator)
        let result = try RecoveryJournalResult(reservation: wrongReservation, outcome: .unchanged)
        await #expect(throws: RecoveryJournalError.invalidRecord) { try await journal.seal(result, for: first) }
        try await store.inject(key: binding.prefix + "results/1", record: result)
        await #expect(throws: RecoveryJournalError.invalidRecord) { try await journal.history(minimumTip: 1) }
    }

    @Test
    func historyRequiresExplicitEpochBoundariesAndCurrentWriter() async throws {
        let store = JournalTestStore()
        let original = try journal(store)
        let first = try reservation(at: 1)
        _ = try await original.reserve(first)
        try await original.seal(.init(reservation: first, outcome: .unchanged), for: first)
        let replacementBinding = RecoveryJournalBinding(
            environmentID: binding.environmentID, datasetGeneration: binding.datasetGeneration, writerEpoch: 3
        )
        let replacement = try RecoveryJournal(
            store: store,
            reservationAuthority: store,
            binding: replacementBinding,
            epochStarts: [.init(epoch: 1, firstSequence: 1), .init(epoch: 2, firstSequence: 2), .init(epoch: 3, firstSequence: 2)]
        )
        let second = try reservation(at: 2, binding: replacementBinding)
        await #expect(throws: RecoveryJournalError.wrongBinding) { try await replacement.reserve(first) }
        #expect(try await replacement.reserve(second) == .confirmed)
        #expect(try await replacement.history(minimumTip: 2).sealedPrefix == 1)
        await #expect(throws: RecoveryJournalError.wrongBinding) { try await original.history(minimumTip: 2) }
    }

    @Test
    func changingEnumerationAndDuplicateOperationAreRejected() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        _ = try await journal.reserve(first)
        let result = try RecoveryJournalResult(reservation: first, outcome: .unchanged)
        await store.addAfterNextListing(key: binding.prefix + "results/1", bytes: try RecoveryJournalEncoding.encode(result))
        await #expect(throws: RecoveryJournalError.historyChanged) { try await journal.history(minimumTip: 1) }
        let duplicate = try reservation(at: 2, operationID: first.operationID)
        try await store.inject(key: binding.prefix + "reservations/2", record: duplicate)
        await #expect(throws: RecoveryJournalError.incompleteHistory) { try await journal.history(minimumTip: 2) }
    }

    @Test
    func recoveryChecksExactReadBeyondListedTipAndRejectsUnknownKeys() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        _ = try await journal.reserve(first)
        await store.omitFromListing(binding.prefix + "reservations/1")
        await #expect(throws: RecoveryJournalError.historyChanged) { try await journal.history(minimumTip: 0) }
        await store.omitFromListing(nil)
        try await store.inject(key: binding.prefix + "reservations/01", record: first)
        await #expect(throws: RecoveryJournalError.incompleteHistory) { try await journal.history(minimumTip: 1) }
    }
}


extension RecoveryJournalTests {
    @Test
    func historyRefusesObjectAndByteLimitsAndOversizedStoredRecord() async throws {
        let store = JournalTestStore()
        let journal = try journal(store)
        let first = try reservation(at: 1)
        _ = try await journal.reserve(first)
        try await journal.seal(.init(reservation: first, outcome: .unchanged), for: first)
        let limitedObjects = try self.journal(store, limits: .init(maximumObjects: 1, maximumPages: 1, maximumHistoryBytes: 10_000))
        await #expect(throws: RecoveryJournalError.historyLimitExceeded) { try await limitedObjects.history(minimumTip: 1) }
        let limitedBytes = try self.journal(store, limits: .init(maximumObjects: 2, maximumPages: 1, maximumHistoryBytes: 1))
        await #expect(throws: RecoveryJournalError.historyLimitExceeded) { try await limitedBytes.history(minimumTip: 1) }
        await store.inject(key: binding.prefix + "reservations/1", bytes: Data(repeating: 0, count: RecoveryJournalEncoding.maximumBytes + 1))
        await #expect(throws: RecoveryJournalError.invalidRecord) { try await journal.history(minimumTip: 1) }
    }

    @Test
    func versionOneScopeEncodingHasStableBytesAndDigest() throws {
        let identifier = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        let scopes = RecoveryJournalScopes(read: [], write: [.team(identifier)])
        let expected = Data(#"{"read":[],"write":[{"team":{"_0":"00000000-0000-0000-0000-000000000003"}}]}"#.utf8)
        let bytes = try RecoveryJournalEncoding.encode(scopes)
        #expect(bytes == expected)
        #expect(RecoveryJournalEncoding.digest(bytes).base64EncodedString() == "IZjEKVP340UwnC8XtYr2Wgt7WCrI/Vi4z27g3IbrkXI=")
    }

    @Test
    func canonicalScopesAndRestrictionCascades() throws { // swiftlint:disable:this function_body_length
        let study = UUID()
        let anotherStudy = UUID()
        let original = try reservation(at: 1)
        let write = [RecoveryScopeID.study(team: team, study: study), .study(team: team, study: anotherStudy), .team(team)]
        let invitations: [RecoveryMembershipEffect.InvitationRevocation] = [
            .init(invitationID: UUID(), effectiveAtMicroseconds: 100, auditID: UUID()),
            .init(invitationID: UUID(), effectiveAtMicroseconds: 101, auditID: UUID())
        ]
        let grants: [RecoveryMembershipEffect.GrantRevocation] = [
            .init(studyID: study, grantID: UUID(), kind: .dataReader, effectiveAtMicroseconds: 102, auditID: UUID()),
            .init(studyID: anotherStudy, grantID: UUID(), kind: .studyEditor, effectiveAtMicroseconds: 103, auditID: UUID())
        ]
        let operation = RecoveryMembershipOperation(
            action: try original.operation.membership.action,
            teamID: team,
            membershipID: try original.operation.membership.membershipID,
            principalID: try original.operation.membership.principalID,
            predecessorRole: try original.operation.membership.predecessorRole,
            predecessorVersion: try original.operation.membership.predecessorVersion,
            invitationIDs: invitations.map(\.invitationID),
            grantIDs: grants.map(\.grantID)
        )
        let left = try RecoveryJournalReservation(
            binding: binding,
            sequence: 1,
            operationID: original.operationID,
            scopes: .init(read: [], write: write),
            operation: operation
        )
        let right = try RecoveryJournalReservation(
            binding: binding,
            sequence: 1,
            operationID: original.operationID,
            scopes: .init(read: [], write: write.reversed()),
            operation: operation
        )
        #expect(try RecoveryJournalEncoding.encode(left) == RecoveryJournalEncoding.encode(right))
        #expect(left.scopeDigest == right.scopeDigest)
        let audit = UUID()
        let effect = RecoveryMembershipEffect(
            state: .removed, resultingVersion: 5, effectiveAtMicroseconds: 104, auditID: audit, invitations: invitations, grants: grants
        )
        let reversed = RecoveryMembershipEffect(
            state: .removed,
            resultingVersion: 5,
            effectiveAtMicroseconds: 104,
            auditID: audit,
            invitations: invitations.reversed(),
            grants: grants.reversed()
        )
        let result = try RecoveryJournalResult(reservation: left, outcome: .restricted(effect))
        let sameResult = try RecoveryJournalResult(reservation: right, outcome: .restricted(reversed))
        let bytes = try RecoveryJournalEncoding.encode(result)
        #expect(try RecoveryJournalEncoding.encode(sameResult) == bytes)
        #expect(try RecoveryJournalEncoding.decode(RecoveryJournalResult.self, from: bytes) == result)
        #expect(throws: RecoveryJournalError.invalidRecord) { try result.validate(reservation: original) }
    }

    @Test
    func invalidMembershipScopeAndOutcomeAreRefused() throws {
        let original = try reservation(at: 1, action: .demoteAdministrator)
        let invalidScopes: [RecoveryJournalScopes] = [
            .init(read: [.team(team)], write: [.team(team)]),
            .init(read: [], write: [.team(team), .team(team)]),
            .init(read: [], write: [.team(UUID())]),
            .init(read: [.team(UUID())], write: [.team(team)])
        ]
        for scopes in invalidScopes {
            #expect(throws: RecoveryJournalError.invalidRecord) {
                try RecoveryJournalReservation(
                    binding: binding, sequence: 1, operationID: UUID(), scopes: scopes, operation: original.operation
                )
            }
        }
        let effect = RecoveryMembershipEffect(
            state: .removed, resultingVersion: 5, effectiveAtMicroseconds: 100, auditID: UUID(), invitations: [], grants: []
        )
        #expect(throws: RecoveryJournalError.invalidRecord) { try RecoveryJournalResult(reservation: original, outcome: .restricted(effect)) }
        let impossibleDemotion = RecoveryMembershipEffect(
            state: .researcher,
            resultingVersion: 5,
            effectiveAtMicroseconds: 100,
            auditID: UUID(),
            invitations: [],
            grants: [.init(studyID: UUID(), grantID: UUID(), kind: .dataReader, effectiveAtMicroseconds: 100, auditID: UUID())]
        )
        #expect(throws: RecoveryJournalError.invalidRecord) {
            try RecoveryJournalResult(reservation: original, outcome: .restricted(impossibleDemotion))
        }
    }
}
