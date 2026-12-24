//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import Observation
import Testing
@testable import Trove
import TroveAPIClient


extension EnrollmentModelTests {
    @Test
    func confirmedClosureIsSeparateFromLocalWithdrawalAndSurvivesSavedPlanRemoval() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        fixture.locallyStopped = ["enrollment"]
        let model = fixture.model()
        var closed = Self.enrollment()
        closed.studyExecution = .closed
        await fixture.load(model, with: [closed])

        #expect(model.collectionStatus(for: closed) == .closed)
        #expect(!model.isWithdrawalPending(for: closed))
        #expect(model.activeEnrollment(forStudy: closed.studyId) == nil)
        #expect(model.collectingEnrollment(forStudy: closed.studyId) == nil)
        #expect(model.closedEnrollments(excluding: []) == [closed])

        let saved = Self.collection(for: closed, stopped: true)
        #expect(model.collectionStatus(for: saved) == .closed)
        #expect(model.closedEnrollments(excluding: [saved]).isEmpty)
        var differentStudy = saved.plan
        differentStudy.studyId = "different-study"
        let unrelated = ParticipantCollectionState.Collection(plan: differentStudy, isStopped: true)
        #expect(model.collectionStatus(for: unrelated) == .locallyStopped)
        #expect(model.closedEnrollments(excluding: [unrelated]) == [closed])
        // A completed collection refresh removes closed plans, not the confirmed enrollment.
        #expect(model.closedEnrollments(excluding: []) == [closed])
        #expect(fixture.locallyStopped == ["enrollment"])

        fixture.session = Self.session(subject: "replacement")
        #expect(model.closedEnrollments(excluding: []).isEmpty)
    }

    @Test
    func newlyConfirmedClosurePersistsOnlyTheClosedEnrollmentAndRetriesFailure() async {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let active = Self.enrollment()
        var other = Self.enrollment(study: "other-study")
        other.id = "other-enrollment"
        await fixture.load(model, with: [active, other])
        #expect(fixture.locallyStopped.isEmpty)

        var closed = active
        closed.studyExecution = .closed
        fixture.stopFailure = true
        await fixture.load(model, with: [closed, other])
        #expect(model.state.error != nil)
        #expect(fixture.locallyStopped.isEmpty)

        fixture.stopFailure = false
        await fixture.load(model, with: [closed, other])
        #expect(fixture.locallyStopped == [closed.id])
        #expect(model.isCollectionStopped(enrollmentId: closed.id))
        #expect(model.activeEnrollment(forStudy: other.studyId) == other)
        #expect(fixture.withdrawals.started == 0)
        #expect(model.collectionStatus(for: closed) == .closed)
        await fixture.load(model, with: [closed, other])
        #expect(fixture.stopRequests == [closed.id, closed.id])
    }

    @Test
    func anotherLaunchDoesNotRepeatTheStopOfAClosedEnrollment() async {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        var closed = Self.enrollment()
        closed.studyExecution = .closed
        fixture.locallyStopped = [closed.id]
        let model = fixture.model()
        await fixture.load(model, with: [closed])
        #expect(fixture.stopRequests.isEmpty)
        #expect(model.isCollectionStopped(enrollmentId: closed.id))
        #expect(fixture.withdrawals.started == 0)
    }

    @Test
    func aWithdrawalTheServerNeverReceivedIsSentAgainAfterRestart() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        fixture.locallyStopped = ["enrollment"]
        var other = Self.enrollment(study: "other-study")
        other.id = "other-enrollment"
        let model = fixture.model()
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(1)
        fixture.lists.finish([Self.enrollment(), other])
        try await fixture.withdrawals.waitForCount(1)
        let confirmed = Self.enrollment(version: 2, withdrawn: true)
        fixture.withdrawals.finish(confirmed)
        await refresh.value
        #expect(fixture.withdrawals.started == 1)
        #expect(model.state.value == [confirmed, other])
        #expect(!model.isMutating)
    }

    @Test
    func aWithdrawalSentAgainLeavesOtherActionsAvailable() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        fixture.locallyStopped = ["enrollment"]
        let model = fixture.model()
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(1)
        fixture.lists.finish([Self.enrollment()])
        try await fixture.withdrawals.waitForCount(1)
        #expect(!model.isMutating)
        #expect(model.state.isLoaded)

        var other = Self.enrollment(study: "other-study")
        other.id = "other-enrollment"
        let enroll = Task { try await model.enroll(studyId: "other-study") }
        try await fixture.enrollments.waitForCount(1)
        fixture.enrollments.finish(other)
        try await enroll.value

        // The participant's own withdrawal joins the request that is on its way.
        let withdraw = Task { try await model.withdraw(enrollmentId: "enrollment") }
        while fixture.stopRequests.isEmpty { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        let confirmed = Self.enrollment(version: 2, withdrawn: true)
        fixture.withdrawals.finish(confirmed)
        try await withdraw.value
        await refresh.value
        #expect(fixture.withdrawals.started == 1)
        #expect(model.state.value == [confirmed, other])
    }

    /// A closure stop that is recorded while the listing is on its way must not turn into a withdrawal.
    @Test
    func aStopRecordedDuringTheListingIsNotSentAsAWithdrawal() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(1)
        fixture.locallyStopped = ["enrollment"]
        fixture.lists.finish([Self.enrollment()])
        await refresh.value
        #expect(fixture.withdrawals.started == 0)
    }

    @Test
    func closureAndWithdrawalAreBothVisibleWithOrWithoutASavedPlan() async {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        var both = Self.enrollment(withdrawn: true)
        both.studyExecution = .closed
        await fixture.load(model, with: [both])
        let saved = Self.collection(for: both, stopped: true)
        #expect(model.collectionStatus(for: both) == .withdrawnAndClosed)
        #expect(model.collectionStatus(for: saved) == .withdrawnAndClosed)
        #expect(model.collectionStatus(for: saved).isWithdrawn)
        #expect(model.closedEnrollments(excluding: [saved]).isEmpty)
        #expect(model.closedEnrollments(excluding: []) == [both])
        #expect(!model.isWithdrawalPending(for: both))
    }

    @Test
    func confirmedClosureStillStopsCollectionWhenTheViewCancels() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let active = Self.enrollment()
        await fixture.load(model, with: [active])
        var closed = active
        closed.studyExecution = .closed
        let refresh = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        refresh.cancel()
        fixture.lists.finish([closed])
        await refresh.value
        #expect(fixture.locallyStopped == [closed.id])
        #expect(model.isCollectionStopped(enrollmentId: closed.id))
        #expect(fixture.withdrawals.started == 0)
    }

    @Test(arguments: [false, true])
    func supersededConfirmedClosureStillStopsWhenNewerRefreshFails(newerFailsFirst: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let active = Self.enrollment()
        await fixture.load(model, with: [active])
        var closed = active
        closed.studyExecution = .closed
        let earlier = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        let later = Task { await model.refresh() }
        try await fixture.lists.waitForCount(3)
        if newerFailsFirst {
            fixture.lists.fail(at: 1)
            await later.value
            fixture.lists.finish([closed])
        } else {
            fixture.lists.finish([closed])
            await earlier.value
            #expect(model.state.isLoading)
            fixture.lists.fail()
        }
        await later.value
        await earlier.value
        #expect(model.state.error != nil)
        #expect(fixture.stopRequests == [closed.id])
        #expect(fixture.locallyStopped == [closed.id])
        let retained = try #require(model.latestEnrollment(forStudy: closed.studyId))
        #expect(model.collectionStatus(for: retained) == .closed)
        #expect(model.activeEnrollment(forStudy: closed.studyId) == nil)
    }

    @Test
    func overlappingClosuresJoinTheSameStopAndSerializeDistinctEnrollments() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let stops = Replies<Void>()
        fixture.stopReplies = stops
        var first = Self.enrollment()
        var second = Self.enrollment(study: "other-study")
        second.id = "second-enrollment"
        await fixture.load(model, with: [first, second])
        first.studyExecution = .closed
        second.studyExecution = .closed

        let earlier = Task { await model.refresh() }
        try await fixture.lists.waitForCount(2)
        let later = Task { await model.refresh() }
        try await fixture.lists.waitForCount(3)
        fixture.lists.finish([first])
        try await stops.waitForCount(1)

        // Wait for the overlapping response to retain terminal evidence while the first stop is suspended.
        let changes = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = model.state
        } onChange: {
            changes.continuation.yield(())
        }
        fixture.lists.finish([second, first])
        for await _ in changes.stream { break }
        changes.continuation.finish()
        #expect(fixture.stopRequests == [first.id])
        #expect(fixture.locallyStopped.isEmpty)

        stops.finish(())
        try await stops.waitForCount(2)
        #expect(fixture.stopRequests == [first.id, second.id])
        #expect(fixture.locallyStopped == [first.id])
        stops.finish(())
        await earlier.value
        await later.value
        #expect(fixture.stopRequests == [first.id, second.id])
        #expect(Set(fixture.locallyStopped) == [first.id, second.id])
        #expect(model.isCollectionStopped(enrollmentId: first.id))
        #expect(model.isCollectionStopped(enrollmentId: second.id))
        #expect(model.state.isLoaded)
        #expect(model.closedEnrollments(excluding: []).count == 2)
    }

    @Test
    func accountChangeDuringConfirmedClosureCannotStopAnotherEnrollmentOnTheReplacementAccount() async {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        var closed = Self.enrollment()
        closed.studyExecution = .closed
        var second = closed
        second.id = "second-enrollment"
        fixture.onStop = { fixture.session = Self.session(subject: "replacement") }
        await fixture.load(model, with: [closed, second])
        #expect(fixture.stopRequests == [closed.id])
        #expect(model.state.value == nil)
        #expect(!model.isCollectionStopped(enrollmentId: closed.id))
    }

    @Test
    func endedEnrollmentCanBeWithdrawn() async throws {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        var ended = Self.enrollment()
        ended.endsAt = Date(timeIntervalSince1970: 1.5)
        await fixture.load(model, with: [ended])
        #expect(model.collectionStatus(for: ended) == .ended)

        let withdrawal = Task { try await model.withdraw(enrollmentId: ended.id) }
        try await fixture.withdrawals.waitForCount(1)
        #expect(fixture.locallyStopped == [ended.id])
        var withdrawn = Self.enrollment(version: 2, withdrawn: true)
        withdrawn.endsAt = ended.endsAt
        fixture.withdrawals.finish(withdrawn)
        try await withdrawal.value
        #expect(model.collectionStatus(for: withdrawn) == .withdrawn)
        #expect(model.collectingEnrollment(forStudy: ended.studyId) == nil)
    }

    @Test
    func endedWithdrawnAndLocalStopDoNotClaimStudyClosure() async {
        let fixture = Fixture()
        defer { fixture.cancelAll() }
        let model = fixture.model()
        let now = Date(timeIntervalSince1970: 100)
        var ended = Self.enrollment()
        ended.endsAt = now
        await fixture.load(model, with: [ended])
        #expect(model.collectionStatus(for: ended, at: now) == .ended)
        #expect(model.collectionStatus(for: Self.collection(for: ended, stopped: false), at: now) == .ended)
        // Its tasks stay reachable, so a saved response can still be sent.
        #expect(model.activeEnrollment(forStudy: ended.studyId) == nil)
        #expect(model.collectingEnrollment(forStudy: ended.studyId) == ended)
        #expect(model.closedEnrollments(excluding: []).isEmpty)

        let open = Self.enrollment()
        await fixture.load(model, with: [open])
        #expect(model.collectionStatus(for: open, at: now) == .active)
        #expect(model.collectionStatus(for: Self.collection(for: open, stopped: true), at: now) == .locallyStopped)
        fixture.locallyStopped = ["enrollment"]
        fixture.isWithdrawalOffline = true
        await fixture.load(model, with: [open])
        #expect(model.collectionStatus(for: open, at: now) == .locallyStopped)
        #expect(model.isWithdrawalPending(for: open))

        let withdrawn = Self.enrollment(withdrawn: true)
        await fixture.load(model, with: [withdrawn])
        #expect(model.collectionStatus(for: withdrawn, at: now) == .withdrawn)
        #expect(model.collectionStatus(for: Self.collection(for: withdrawn, stopped: true), at: now) == .withdrawn)
        #expect(!model.isWithdrawalPending(for: withdrawn))
        #expect(model.closedEnrollments(excluding: []).isEmpty)

        // A locally saved explicit closure is itself confirmed evidence. A
        // generic stop on an older plan is not evidence of server closure.
        fixture.session = Self.session(subject: "replacement")
        var confirmedPlan = Self.collection(for: open, stopped: true).plan
        confirmedPlan.studyExecution = .closed
        #expect(model.collectionStatus(for: .init(plan: confirmedPlan, isStopped: true), at: now) == .closed)
        #expect(model.collectionStatus(for: Self.collection(for: open, stopped: true), at: now) == .locallyStopped)
    }
}
