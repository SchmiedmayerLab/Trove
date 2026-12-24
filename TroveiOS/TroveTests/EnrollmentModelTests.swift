//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import Testing
@testable import Trove
import TroveAPIClient


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EnrollmentModelTests {
    @Test(arguments: [false, true])
    func latestRefreshWinsEvenWhenEarlierRequestFails(earlierFails: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let first = Task { await model.refresh() }
        try await fixture.lists.waitForCount(1)
        let second = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        fixture.lists.finish([Self.enrollment(version: 2)], at: 1)
        await second.value
        if earlierFails {
            fixture.lists.fail()
        } else {
            fixture.lists.finish([Self.enrollment(version: 1)])
        }
        await first.value
        #expect(model.state.value?.first?.stateVersion == 2)
        #expect(model.state.isLoaded)
    }

    @Test
    func refreshCannotReplaceWithdrawalAndRefreshDuringMutationIsSkipped() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        let withdrawal = Task { try await model.withdraw(enrollmentId: "enrollment") }
        try await fixture.withdrawals.waitForCount(1)
        await model.refresh()
        #expect(fixture.lists.started == 2)
        #expect(model.isMutating)
        let withdrawn = Self.enrollment(version: 2, withdrawn: true)
        fixture.withdrawals.finish(withdrawn)
        try await withdrawal.value
        fixture.lists.finish([Self.enrollment()])
        await refresh.value
        #expect(model.state.value == [withdrawn])
        #expect(model.activeEnrollment(forStudy: "study") == nil)
        #expect(!model.isMutating)
    }

    @Test(arguments: ["participant", "other"])
    func sessionChangeHidesStoredValuesBeforeInvalidationCallback(nextSubject: String) async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        fixture.session = nil
        #expect(model.state.value == nil)
        #expect(model.latestEnrollment(forStudy: "study") == nil)
        fixture.session = Self.session(subject: nextSubject)
        #expect(model.state.value == nil)
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        model.synchronizeSession()
        fixture.lists.finish([])
        await refresh.value
        #expect(model.state.isLoaded)
        #expect(model.state.value?.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func oldMutationCannotPublishOrUnlockNewAccountMutation(oldFails: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [])
        let old = Task { try await model.enroll(studyId: "study") }
        try await fixture.enrollments.waitForCount(1)
        fixture.session = Self.session(subject: "other")
        #expect(!model.isMutating)
        #expect(model.state.value == nil)
        await fixture.load(model, with: [])
        let current = Task { try await model.enroll(studyId: "other-study") }
        try await fixture.enrollments.waitForCount(2)
        if oldFails {
            fixture.enrollments.fail()
        } else {
            fixture.enrollments.finish(Self.enrollment())
        }
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(model.isMutating)
        #expect(model.state.value?.isEmpty == true)
        let accepted = Self.enrollment(participant: "other", study: "other-study")
        fixture.enrollments.finish(accepted)
        try await current.value
        #expect(model.state.value == [accepted])
        #expect(!model.isMutating)
        #expect(fixture.requestedSessions.map(\.subject) == ["participant", "participant", "other", "other"])
    }

    @Test
    func obsoleteCancelledRefreshCannotResetNewLoadingState() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        let old = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        let current = Task { await model.refresh() }
        try await fixture.lists.waitForCount(3)
        old.cancel()
        fixture.lists.fail()
        await old.value
        #expect(model.state.isLoading)
        fixture.lists.finish([Self.enrollment(version: 2)])
        await current.value
        #expect(model.state.value?.first?.stateVersion == 2)
    }

    @Test
    func cancelledCurrentRefreshRestoresLastResolvedValue() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        refresh.cancel()
        fixture.lists.fail()
        await refresh.value
        #expect(model.state.isLoaded)
        #expect(model.state.value == [Self.enrollment()])
    }

    @Test
    func loggedOutRefreshAndUnavailableMutationDoNotSendRequests() async throws {
        let fixture = Fixture()
        fixture.session = nil
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await model.refresh()
        await #expect(throws: EnrollmentModelError.self) { try await model.enroll(studyId: "study") }
        #expect(fixture.requestedSessions.isEmpty)
        #expect(model.state.value == nil)
    }

    @Test
    func receivedMutationResultRemainsAuthoritativeAfterViewTaskCancellation() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        let withdrawal = Task { try await model.withdraw(enrollmentId: "enrollment") }
        try await fixture.withdrawals.waitForCount(1)
        withdrawal.cancel()
        let accepted = Self.enrollment(version: 2, withdrawn: true)
        fixture.withdrawals.finish(accepted)
        try await withdrawal.value
        #expect(model.state.value == [accepted])
        #expect(!model.isMutating)
    }

    @Test
    func offlineWithdrawalKeepsTheLocalStopWithoutClaimingServerSuccess() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        let withdrawal = Task { try await model.withdraw(enrollmentId: "enrollment") }
        try await fixture.withdrawals.waitForCount(1)
        #expect(fixture.locallyStopped == ["enrollment"])
        fixture.withdrawals.fail()
        await #expect(throws: URLError.self) { try await withdrawal.value }
        #expect(model.state.value?.first?.withdrawnAt == nil)
        #expect(fixture.locallyStopped == ["enrollment"])
        #expect(model.isWithdrawalPending(for: Self.enrollment()))
        fixture.isWithdrawalOffline = true
        let reopened = fixture.model()
        await fixture.load(reopened, with: [Self.enrollment()])
        #expect(reopened.isWithdrawalPending(for: Self.enrollment()))
        #expect(!reopened.isWithdrawalPending(for: Self.enrollment(withdrawn: true)))
    }

    @Test
    func failedLocalStopDoesNotSendWithdrawalOrReportSuccess() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        fixture.stopFailure = true
        await #expect(throws: EnrollmentModelError.self) { try await model.withdraw(enrollmentId: "enrollment") }
        #expect(fixture.withdrawals.started == 0 && fixture.locallyStopped.isEmpty)
        #expect(model.state.value?.first?.withdrawnAt == nil)
    }

    @Test
    func accountChangeAfterLocalStopCannotSendWithdrawalAsTheNewAccount() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        await fixture.load(model, with: [Self.enrollment()])
        fixture.onStop = { fixture.session = Self.session(subject: "other-participant") }
        await #expect(throws: CancellationError.self) { try await model.withdraw(enrollmentId: "enrollment") }
        #expect(fixture.withdrawals.started == 0)
        #expect(model.state.value == nil)
    }
}


extension EnrollmentModelTests {
    @Test
    func savedWithdrawalStopsBeforeOfflineDiscoveryWithoutLoadedProfileOrEnrollments() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let captured = try #require(fixture.session)
        let withdrawal = Task { try await model.withdrawSavedCollection(enrollmentId: "enrollment", for: captured) }
        try await fixture.lists.waitForCount(1)
        #expect(fixture.locallyStopped == ["enrollment"])
        #expect(model.isCollectionStopped(enrollmentId: "enrollment"))
        #expect(fixture.withdrawals.started == 0)
        await #expect(throws: EnrollmentModelError.self) {
            try await model.withdrawSavedCollection(enrollmentId: "enrollment", for: captured)
        }
        fixture.lists.fail()
        await #expect(throws: URLError.self) { try await withdrawal.value }
        #expect(model.state.value == nil && model.state.error != nil)
        #expect(model.isCollectionStopped(enrollmentId: "enrollment"))
        #expect(fixture.withdrawals.started == 0)
    }

    @Test(arguments: [false, true])
    func savedWithdrawalReconcilesLostReplyAndRetainsTheCompleteEnrollmentList(alreadyWithdrawn: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let captured = try #require(fixture.session)
        let withdrawal = Task { try await model.withdrawSavedCollection(enrollmentId: "enrollment", for: captured) }
        try await fixture.lists.waitForCount(1)
        var other = Self.enrollment(study: "other-study")
        other.id = "other-enrollment"
        let confirmed = Self.enrollment(version: 2, withdrawn: true)
        fixture.lists.finish([alreadyWithdrawn ? confirmed : Self.enrollment(), other])
        if !alreadyWithdrawn {
            try await fixture.withdrawals.waitForCount(1)
            fixture.withdrawals.finish(confirmed)
        }
        try await withdrawal.value
        #expect(fixture.withdrawals.started == (alreadyWithdrawn ? 0 : 1))
        #expect(model.state.value == [confirmed, other])
        #expect(!model.isWithdrawalPending(for: confirmed))
    }

    @Test
    func staleSavedConfirmationCannotStopOrContactTheReplacementAccount() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let captured = try #require(fixture.session)
        let model = fixture.model()
        fixture.session = Self.session(subject: "other")
        await #expect(throws: CancellationError.self) {
            try await model.withdrawSavedCollection(enrollmentId: "enrollment", for: captured)
        }
        #expect(fixture.locallyStopped.isEmpty && fixture.requestedSessions.isEmpty)
    }

    @Test
    func failedSavedStopDoesNotStartServerDiscovery() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let captured = try #require(fixture.session)
        let model = fixture.model()
        fixture.stopFailure = true
        await #expect(throws: EnrollmentModelError.self) {
            try await model.withdrawSavedCollection(enrollmentId: "enrollment", for: captured)
        }
        #expect(fixture.locallyStopped.isEmpty && fixture.requestedSessions.isEmpty)
    }
}


extension EnrollmentModelTests {
    static func session(subject: String = "participant") -> KeycloakSessionSnapshot {
        KeycloakSessionSnapshot(generation: UUID(), issuer: URL(string: "https://identity.example/realm")!, subject: subject)
    }

    static func collection(for enrollment: Trove.Enrollment, stopped: Bool) -> ParticipantCollectionState.Collection {
        .init(
            plan: .init(
                enrollmentId: enrollment.id,
                studyId: enrollment.studyId,
                title: .init([.enUS: "Saved Study"]),
                endsAt: enrollment.endsAt,
                stateVersion: enrollment.stateVersion,
                asOf: Date(timeIntervalSince1970: 1),
                windows: [],
                studyExecution: .active
            ),
            isStopped: stopped
        )
    }

    static func enrollment(
        version: Int64 = 1, participant: String = "participant", study: String = "study", withdrawn: Bool = false
    ) -> Trove.Enrollment {
        .init(
            id: "enrollment",
            studyId: study,
            participantId: participant,
            currentRevision: 1,
            stateVersion: version,
            enrolledAt: Date(timeIntervalSince1970: 1),
            withdrawnAt: withdrawn ? Date(timeIntervalSince1970: 2) : nil,
            studyExecution: .active
        )
    }
}


extension EnrollmentModelTests {
    @MainActor
    final class Fixture {
        var session: KeycloakSessionSnapshot? = EnrollmentModelTests.session()
        let lists = Replies<[Trove.Enrollment]>()
        let enrollments = Replies<Trove.Enrollment>()
        let withdrawals = Replies<Trove.Enrollment>()
        var requestedSessions: [KeycloakSessionSnapshot] = []
        var locallyStopped: [String] = []
        var stopRequests: [String] = []
        var stopFailure = false
        var isWithdrawalOffline = false
        var stopReplies: Replies<Void>?
        var onStop: (() -> Void)?

        func model() -> EnrollmentModel {
            EnrollmentModel(transport: .init(
                session: { self.session },
                list: { session in
                    self.requestedSessions.append(session)
                    return try await self.lists.request()
                },
                enroll: { session, _, _ in
                    self.requestedSessions.append(session)
                    return try await self.enrollments.request()
                },
                stopCollection: { _, enrollmentID in
                    self.stopRequests.append(enrollmentID)
                    if let replies = self.stopReplies { try await replies.request() }
                    if self.stopFailure { throw EnrollmentModelError.enrollmentStateUnavailable }
                    if !self.locallyStopped.contains(enrollmentID) { self.locallyStopped.append(enrollmentID) }
                    self.onStop?()
                },
                stoppedEnrollments: { _ in Set(self.locallyStopped) },
                withdraw: { session, enrollmentID in
                    #expect(self.locallyStopped.contains(enrollmentID))
                    self.requestedSessions.append(session)
                    if self.isWithdrawalOffline { throw URLError(.notConnectedToInternet) }
                    return try await self.withdrawals.request()
                }
            ))
        }

        func load(_ model: EnrollmentModel, with values: [Trove.Enrollment]) async {
            let count = lists.started + 1
            let load = Task { await model.refresh() }
            do {
                try await lists.waitForCount(count)
                lists.finish(values)
            } catch {
                Issue.record(error)
                cancelAll()
            }
            await load.value
        }

        func cancelAll() {
            lists.cancelAll()
            enrollments.cancelAll()
            withdrawals.cancelAll()
            stopReplies?.cancelAll()
        }
    }

    /// One response per explicitly observed request, without network, sleep or global fixtures.
    @MainActor
    final class Replies<Value: Sendable> {
        private var pending: [CheckedContinuation<Value, any Error>] = []
        private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(16))
        private(set) var started = 0

        func request() async throws -> Value {
            try await withCheckedThrowingContinuation { continuation in
                pending.append(continuation)
                started += 1
                events.continuation.yield(())
            }
        }

        func waitForCount(_ count: Int) async throws {
            if started >= count {
                return
            }
            for await _ in events.stream where started >= count {
                return
            }
            throw CancellationError()
        }

        func finish(_ value: Value, at index: Int = 0) {
            pending.remove(at: index).resume(returning: value)
        }

        func fail(at index: Int = 0) {
            pending.remove(at: index).resume(throwing: URLError(.networkConnectionLost))
        }

        func cancelAll() {
            pending.forEach { $0.resume(throwing: CancellationError()) }
            pending.removeAll()
            events.continuation.finish()
        }
    }
}
