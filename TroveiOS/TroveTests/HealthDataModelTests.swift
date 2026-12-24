//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct HealthDataModelTests {
    @Test
    func explicitDocumentReviewCanBeCanceledAndRetriedWithoutPublishingStaleStatus() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        let review = Task { await model.run(.reviewDocuments) }
        await fixture.waitForStart()
        #expect(model.isReviewingDocuments)
        model.cancelDocumentReview()
        fixture.finish(.ready, at: 0)
        await review.value
        #expect(fixture.cancellations == [true])
        #expect(!model.isBusy && model.status == .documentReviewCancelled)
        let retry = Task { await model.run(.reviewDocuments) }
        await fixture.waitForStart()
        fixture.finish(.waiting, at: 1)
        await retry.value
        #expect(fixture.actions == [.reviewDocuments, .reviewDocuments])
        #expect(!model.isReviewingDocuments && model.status == .waiting)
    }

    @Test
    func backgroundWakeUsesCaptureWithoutDocumentReview() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        let session = try #require(fixture.session)
        let wake = Task { await model.receiveHealthUpdate(for: session, context: .background) }
        await fixture.waitForStart()
        #expect(fixture.actions == [.capture])
        #expect(!model.isReviewingDocuments)
        fixture.finish(.ready, at: 0)
        await wake.value
    }

    @Test
    func repeatedActionsCannotStartConcurrentCollection() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        let first = Task { await model.run(.sync) }
        await fixture.waitForStart()
        #expect(model.isBusy)
        await model.run(.setUp)
        #expect(fixture.completions.count == 1)
        fixture.finish(.syncFinished, at: 0)
        await first.value
        #expect(!model.isBusy && model.status == .syncFinished)
    }

    @Test
    func oldSessionCannotPublishOrUnlockANewSessionOperation() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        let first = Task { await model.run(.sync) }
        await fixture.waitForStart()
        fixture.session = try Fixture.session()
        #expect(model.status == .signedOut && !model.isBusy)
        let second = await fixture.start { await model.run(.refresh) }
        #expect(fixture.completions.count == 1, "The old journal must close before another session opens it.")
        fixture.finish(.syncFinished, at: 0)
        await first.value
        await fixture.waitForStart()
        #expect(fixture.cancellations == [true])
        #expect(model.isBusy && model.status != .syncFinished)
        fixture.finish(.ready, at: 1)
        await second.value
        #expect(!model.isBusy && model.status == .ready)
    }

    @Test
    func cancelledOperationPreservesTheLastVisibleState() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        let first = Task { await model.run(.refresh) }
        await fixture.waitForStart()
        fixture.finish(.ready, at: 0)
        await first.value
        let sync = Task { await model.run(.sync) }
        await fixture.waitForStart()
        sync.cancel()
        fixture.finish(.syncFinished, at: 1)
        await sync.value
        #expect(!model.isBusy && model.status == .ready)
    }

    @Test
    func observerWakeWaitsForItsOwnCaptureRatherThanJoiningAnOlderQuery() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let first = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let update = await fixture.start { await model.receiveHealthUpdate(for: captured, context: .foreground) }
        #expect(fixture.actions == [.sync])
        fixture.finish(.syncFinished, at: 0)
        await first.value
        await fixture.waitForStart()
        #expect(fixture.actions == [.sync, .capture])
        #expect(fixture.cancellations == [false])
        fixture.finish(.waiting, at: 1)
        await update.value
        #expect(!model.isBusy && model.status == .waiting)
    }

    @Test
    func cancelledObserverWaitDoesNotCancelAnotherOwnersOperation() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let first = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let update = await fixture.start { await model.receiveHealthUpdate(for: captured, context: .foreground) }
        update.cancel()
        await update.value
        #expect(fixture.actions == [.sync] && model.isBusy)
        fixture.finish(.syncFinished, at: 0)
        await first.value
        #expect(fixture.cancellations == [false])
    }

    @Test(arguments: [HealthDataModel.Action.sync, .manualSync])
    func backgroundWakeCancelsUploadThenWaitsForCleanupBeforeCapturing(sync: HealthDataModel.Action) async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let first = Task { await model.run(sync) }
        await fixture.waitForStart()
        let update = await fixture.start { await model.receiveHealthUpdate(for: captured, context: .background) }
        #expect(fixture.actions == [sync])
        fixture.finish(.syncFinished, at: 0)
        await first.value
        await fixture.waitForStart()
        #expect(fixture.cancellations == [true])
        #expect(fixture.actions == [sync, .capture])
        #expect(model.status != .syncFinished)
        fixture.finish(.waiting, at: 1)
        await update.value
        #expect(!model.isBusy && model.status == .waiting)
    }

    @Test
    func changingAccountReleasesOldObserverWaitWithoutRedirectingItsQuery() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let first = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let update = await fixture.start { await model.receiveHealthUpdate(for: captured, context: .foreground) }
        fixture.session = try Fixture.session()
        model.invalidateSession()
        await update.value
        #expect(fixture.actions == [.sync])
        #expect(model.status == .signedOut && !model.isBusy)
        fixture.finish(.syncFinished, at: 0)
        await first.value
        #expect(fixture.cancellations == [true])
        #expect(model.status == .signedOut)
    }

    @Test
    func staleObserverCallbackCannotStartWorkForTheReplacementAccount() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        fixture.session = try Fixture.session()
        await model.receiveHealthUpdate(for: captured, context: .background)
        #expect(fixture.actions.isEmpty && model.status == .signedOut)
    }

    @Test
    func expiredCaptureBudgetCancelsButStillWaitsForJournalCleanup() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let deadline = AsyncStream<Void>.makeStream()
        let model = fixture.model { for await _ in deadline.stream { break } }
        let update = Task { await model.receiveHealthUpdate(for: captured, context: .background) }
        await fixture.waitForStart()
        deadline.continuation.finish()
        await fixture.waitForCancellation()
        #expect(model.isBusy)
        await model.run(.refresh)
        #expect(fixture.actions == [.capture], "The cancelled journal still owns the operation until it closes.")
        fixture.finish(.syncFinished, at: 0)
        await update.value
        #expect(!model.isBusy && model.status != .syncFinished)
        #expect(fixture.cancellations == [true])
    }

    @Test
    func alreadyCancelledBackgroundWakeDoesNotCancelAnActiveUpload() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let upload = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let update = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.receiveHealthUpdate(for: captured, context: .background)
        }
        await update.value
        fixture.finish(.syncFinished, at: 0)
        await upload.value
        #expect(fixture.actions == [.sync] && fixture.cancellations == [false])
    }

    @Test
    func withdrawalWaitsForJournalCleanupAndExcludesQueuedObserverCapture() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let sync = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let observer = await fixture.start { await model.receiveHealthUpdate(for: captured, context: .foreground) }
        let withdrawal = Task { try await model.stopCollection(enrollmentId: "enrollment", for: captured) }
        await fixture.waitForCancellation()
        #expect(model.isBusy && fixture.stops.isEmpty)
        await model.run(.capture)
        #expect(fixture.actions == [.sync])
        fixture.finish(.syncFinished, at: 0)
        await sync.value
        try await withdrawal.value
        await observer.value
        #expect(fixture.cancellations == [true])
        #expect(fixture.stops == ["enrollment"] && fixture.actions == [.sync])
        #expect(!model.isBusy && model.status == .refreshNeeded && model.needsAutomaticRetry)
    }

    @Test
    func accountChangeWhileWaitingToStopDoesNotWriteUnderReplacementSession() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let model = fixture.model()
        let sync = Task { await model.run(.sync) }
        await fixture.waitForStart()
        let withdrawal = Task { try await model.stopCollection(enrollmentId: "enrollment", for: captured) }
        await fixture.waitForCancellation()
        fixture.session = try Fixture.session()
        model.invalidateSession()
        await #expect(throws: CancellationError.self) { try await withdrawal.value }
        #expect(fixture.stops.isEmpty)
        fixture.finish(.syncFinished, at: 0)
        await sync.value
        #expect(model.status == .signedOut && !model.isBusy)
    }

    @Test
    func knownFailuresHaveSafeLocalizableStates() {
        #expect(HealthDataStatus(error: EventDeliveryJournal.JournalError.staleCheckpoint) == .refreshNeeded)
        #expect(HealthDataStatus(error: EventDeliveryJournal.JournalError.staleCollectionState) == .refreshNeeded)
        #expect(HealthDataStatus(error: EventDeliveryJournal.JournalError.corruptJournal) == .blocked)
        #expect(HealthDataStatus(error: EventDeliveryJournal.JournalError.sourceRevoked) == .revoked)
        #expect(HealthDataStatus(error: ParticipantCollectionSnapshot.CollectionError.collectionNotAuthorized) == .notAuthorized)
        #expect(HealthDataStatus(error: URLError(.notConnectedToInternet)) == .unavailable)
    }
}


extension HealthDataModelTests {
    @Test
    func confirmedClosureFromEnrollmentRefreshStopsRunningAcquisition() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let health = fixture.model()
        let active = Trove.Enrollment(
            id: "enrollment",
            studyId: "study",
            participantId: "participant",
            currentRevision: 1,
            stateVersion: 1,
            enrolledAt: Date(timeIntervalSince1970: 1),
            studyExecution: .active
        )
        var enrollment = active
        let model = EnrollmentModel(transport: .init(
            session: { fixture.session },
            list: { _ in [enrollment] },
            enroll: { _, _, _ in throw EnrollmentModelError.enrollmentStateUnavailable },
            stopCollection: { session, id in try await health.stopCollection(enrollmentId: id, for: session) },
            stoppedEnrollments: { _ in Set(fixture.stops) },
            withdraw: { _, _ in throw EnrollmentModelError.enrollmentStateUnavailable }
        ))
        await model.refresh()
        #expect(model.collectionStatus(for: active) == .active)
        let capture = Task { await health.run(.capture) }
        await fixture.waitForStart()
        let observer = await fixture.start { await health.receiveHealthUpdate(for: captured, context: .foreground) }

        enrollment.studyExecution = .closed
        enrollment.stateVersion = 2
        let refresh = Task { await model.refresh() }
        await fixture.waitForCancellation()
        #expect(health.isBusy && fixture.stops.isEmpty)
        await health.run(.capture)
        #expect(fixture.actions == [.capture])
        fixture.finish(.syncFinished, at: 0)
        await capture.value
        await refresh.value
        await observer.value

        #expect(fixture.cancellations == [true])
        #expect(fixture.stops == [enrollment.id])
        #expect(fixture.actions == [.capture])
        #expect(health.status == .refreshNeeded)
        #expect(model.isCollectionStopped(enrollmentId: enrollment.id))
        #expect(model.collectionStatus(for: enrollment) == .closed)
        #expect(model.state.value == [enrollment])
    }
}


extension HealthDataModelTests {
    @MainActor
    private final class Fixture {
        var session: KeycloakSessionSnapshot?
        var completions: [CheckedContinuation<HealthDataStatus, Never>?] = []
        var actions: [HealthDataModel.Action] = []
        var cancellations: [Bool] = []
        var stops: [String] = []
        private let starts = AsyncStream<Void>.makeStream()
        private let cancellationRequests = AsyncStream<Void>.makeStream()

        init() throws { session = try Self.session() }

        static func session() throws -> KeycloakSessionSnapshot {
            .init(generation: UUID(), issuer: try #require(URL(string: "https://identity.example/realm")), subject: "participant")
        }

        func model(
            waitForDeadline: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(20)) }
        ) -> HealthDataModel {
            HealthDataModel(
                transport: .init(
                    session: { self.session },
                    run: { action, _ in
                        self.actions.append(action)
                        let cancelled = self.cancellationRequests.continuation
                        let result = await withTaskCancellationHandler {
                            await withCheckedContinuation { continuation in
                                self.completions.append(continuation)
                                self.starts.continuation.yield(())
                            }
                        } onCancel: {
                            cancelled.yield(())
                        }
                        self.cancellations.append(Task.isCancelled)
                        return result
                    },
                    stopCollection: { enrollmentID, _ in
                        self.stops.append(enrollmentID)
                        return nil
                    }
                ),
                waitForCaptureDeadline: waitForDeadline
            )
        }

        func start(_ operation: @escaping @MainActor () async -> Void) async -> Task<Void, Never> {
            let entered = AsyncStream<Void>.makeStream()
            let task = Task {
                entered.continuation.yield(())
                await operation()
                entered.continuation.finish()
            }
            for await _ in entered.stream { break }
            return task
        }

        func waitForStart() async {
            for await _ in starts.stream { break }
        }

        func waitForCancellation() async {
            for await _ in cancellationRequests.stream { break }
        }

        func finish(_ value: HealthDataStatus, at index: Int) {
            completions[index]?.resume(returning: value)
            completions[index] = nil
        }
    }
}
