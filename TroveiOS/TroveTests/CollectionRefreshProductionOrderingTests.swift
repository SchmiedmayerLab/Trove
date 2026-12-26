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
import TroveSensorKit
import UIKit


extension CollectionRefreshRuntimeTests {
    @MainActor
    private final class RevocationProbe {
        enum Step: Equatable {
            case persist, stop(SensorKitCollectionSource), discover, healthKit
        }

        var steps: [Step] = []
        var failDiscovery = false
        var failHealthKit = false
        var holdStop = false
        private unowned let fixture: Fixture
        private let journal: EventDeliveryJournal
        private let stopping = AsyncStream<Void>.makeStream()
        private let finished = AsyncStream<Void>.makeStream()
        private var blockedStop: CheckedContinuation<Void, Never>?

        init(fixture: Fixture, journal: EventDeliveryJournal) {
            self.fixture = fixture
            self.journal = journal
        }

        func refresh(_ captured: KeycloakSessionSnapshot) async throws -> HealthDataStatus {
            defer { finished.continuation.yield(()) }
            let checkSession: @MainActor @Sendable () throws -> Void = {
                try CollectionRefreshDeadline.check()
                guard self.fixture.session == captured else { throw CancellationError() }
            }
            let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { source, checkSession in
                try checkSession()
                await self.stop(source)
            })
            let (_, statuses) = try await HealthDataSession.runCollectionAdapters(
                .refreshPlans,
                journal: journal,
                recording: recording,
                authority: .init(
                    scope: journal.scope,
                    checkSession: checkSession,
                    discover: {
                        self.steps.append(.discover)
                        if self.failDiscovery { throw RegistrationFailure.transport }
                        return true
                    },
                    makeClient: { throw RegistrationFailure.transport }
                ),
                adapters: { revoked in
                    steps.append(.healthKit)
                    #expect(revoked)
                    if failHealthKit { throw RegistrationFailure.transport }
                    return [.revoked]
                }
            )
            return try #require(statuses.first)
        }

        func waitForStop() async { for await _ in stopping.stream { break } }
        func waitForRefreshToReturn() async { for await _ in finished.stream { break } }

        func resumeStop() {
            blockedStop?.resume()
            blockedStop = nil
        }

        private func stop(_ sensor: SensorKitCollectionSource) async {
            steps.append(.stop(sensor))
            if holdStop, sensor == .onWrist {
                await withCheckedContinuation { continuation in
                    blockedStop = continuation
                    stopping.continuation.yield(())
                }
            }
        }
    }

    @Test
    func restoredWakeCoalescesAndRunsOnceAfterRegistration() async throws {
        let fixture = try Fixture()
        let account = try #require(fixture.session)
        try await fixture.confirmRegistrationBeforeColdLaunch()
        fixture.beginRetainedRestoration()
        fixture.session = nil
        fixture.holdUploads = true
        let runtime = fixture.runtime()
        runtime.start()

        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()
        #expect(fixture.session == nil && fixture.actions.isEmpty)
        let previousUploads = fixture.uploads.count
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        #expect(fixture.uploads.count == previousUploads)
        try fixture.finishSignIn(as: account, retained: true)
        let restored = try #require(fixture.session)
        #expect(restored.subject == account.subject && restored.generation != account.generation)
        await fixture.waitForUpload()
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        #expect(fixture.actions.isEmpty)
        fixture.completeUpload()
        #expect(await wake.value == .newData)
        #expect(fixture.readSessions == [restored])
        await runtime.stop()
    }

    @Test(arguments: [false, true])
    func startupWakeCannotBindToInteractiveLogin(sameAccount: Bool) async throws {
        let fixture = try Fixture()
        let previous = try #require(fixture.session)
        try await fixture.confirmRegistrationBeforeColdLaunch()
        fixture.beginRetainedRestoration()
        fixture.session = nil
        let runtime = fixture.runtime()
        runtime.start()
        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()

        let interactive = sameAccount ? previous : try Fixture.snapshot()
        try fixture.finishSignIn(as: interactive, retained: false)
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        await fixture.waitForOwner()
        #expect(await wake.value == .noData)
        #expect(fixture.readSessions.isEmpty)
        await runtime.stop()
    }

    @Test
    func startupWakeCannotBindToADifferentRetainedAccount() async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        fixture.beginRetainedRestoration()
        fixture.session = nil
        let runtime = fixture.runtime()
        runtime.start()
        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()

        let other = try Fixture.snapshot()
        try fixture.finishSignIn(as: other, retained: true)
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForOwner()
        #expect(await wake.value == .noData)
        #expect(fixture.readSessions.isEmpty)
        await runtime.stop()
    }

    @Test
    func aConnectedOpportunityRetriesInitialTokenAcquisitionOnce() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime()
        runtime.start()
        await fixture.waitForTokenRequest()
        runtime.deviceTokenRegistrationFailed()
        #expect(fixture.tokenRequests == 1)
        fixture.updateConnectivity(false)
        fixture.updateConnectivity(true)
        await fixture.waitForTokenRequest()
        #expect(fixture.tokenRequests == 2)
        runtime.registrationOpportunity()
        runtime.registrationOpportunity()
        #expect(fixture.tokenRequests == 2)
        runtime.deviceTokenRegistrationFailed()
        await fixture.waitForTokenRequest()
        #expect(fixture.tokenRequests == 3)
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForOwner()
        runtime.registrationOpportunity()
        #expect(fixture.tokenRequests == 3)
        #expect(fixture.uploads.count == 1)
        await runtime.stop()
    }

    @Test(arguments: [false, true])
    func knownRevocationStopsSensorsBeforeFallibleWork(failDiscovery: Bool) async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        try await withReopenedJournal(for: captured, prepare: retainRevocation) { journal in
            let probe = RevocationProbe(fixture: fixture, journal: journal)
            probe.failDiscovery = failDiscovery
            probe.failHealthKit = !failDiscovery
            fixture.refresh = probe.refresh
            let runtime = fixture.runtime()
            runtime.start()
            runtime.receiveUpdatedDeviceToken(Fixture.device)
            await fixture.waitForOwner()
            #expect(await runtime.receiveTestNotification(Fixture.wake) == .failed)
            let prefix: [RevocationProbe.Step] = [.stop(.onWrist), .stop(.pedometer), .discover]
            #expect(probe.steps == (failDiscovery ? prefix : prefix + [.healthKit]))
            await runtime.stop()
        }
    }

    @Test(arguments: [false, true])
    func confirmedWakeCompletesWhileSensorCallbackIsSuspended(switchAccounts: Bool) async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        try await withReopenedJournal(for: captured, prepare: retainRevocation) { journal in
            let probe = RevocationProbe(fixture: fixture, journal: journal)
            probe.holdStop = true
            fixture.refresh = probe.refresh
            let runtime = fixture.runtime()
            runtime.start()
            runtime.receiveUpdatedDeviceToken(Fixture.device)
            await fixture.waitForOwner()
            let arrived = ContinuousClock.now
            let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
            let deadline = try #require(await fixture.waitForWake())
            #expect(deadline >= arrived.advanced(by: .seconds(20)))
            #expect(deadline <= ContinuousClock.now.advanced(by: .seconds(20)))
            await probe.waitForStop()

            if switchAccounts {
                fixture.session = try Fixture.snapshot()
            } else {
                fixture.expireWake()
            }
            #expect(await wake.value == .noData)
            #expect(probe.steps == [.stop(.onWrist)])
            probe.resumeStop()
            await probe.waitForRefreshToReturn()

            let model = try #require(fixture.model)
            while model.isBusy { await Task.yield() }
            #expect(probe.steps == [.stop(.onWrist)])
            #expect(fixture.readSessions == [captured])
            #expect(model.status == .signedOut)
            await runtime.stop()
        }
    }

    @Test
    func localWithdrawalRechecksSessionBetweenDeviceStops() async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        var steps: [RevocationProbe.Step] = []
        let stopping = AsyncStream<Void>.makeStream()
        var blockedStop: CheckedContinuation<Void, Never>?
        let model = HealthDataModel(
            transport: .init(
                session: { fixture.session },
                run: { _, _ in .ready },
                stopCollection: { _, owner in
                    #expect(owner == captured)
                    steps.append(.persist)
                    return nil
                },
                recording: .init(configured: { [.onWrist, .pedometer] }, stop: { sensor, checkSession in
                    try checkSession()
                    steps.append(.stop(sensor))
                    if sensor == .onWrist {
                        await withCheckedContinuation { continuation in
                            blockedStop = continuation
                            stopping.continuation.yield(())
                        }
                    }
                })
            )
        )
        let withdrawal = Task { try await model.stopCollection(enrollmentId: UUID().uuidString, for: captured) }
        for await _ in stopping.stream { break }
        fixture.session = try Fixture.snapshot()
        blockedStop?.resume()
        await #expect(throws: CancellationError.self) { try await withdrawal.value }
        #expect(steps == [.persist, .stop(.onWrist)])
        #expect(model.status == .signedOut)
    }

    @Test(arguments: [false, true])
    func interruptedWithdrawalStopsOnlyUnpermittedConfiguredSensorsBeforeFallibleWork(failDiscovery: Bool) async throws {
        let fixture = try Fixture()
        let captured = try #require(fixture.session)
        let sharedSensor = "SRSensor.onWristState"
        let withdrawnSensor = "SRSensor.pedometerData"
        let withdrawn = try sensorPlan(for: [sharedSensor, withdrawnSensor, "SRSensor.visits"])
        let overlapping = try sensorPlan(for: [sharedSensor])
        let ended = try sensorPlan(for: [withdrawnSensor], ended: true)
        let plans = [withdrawn, overlapping, ended]
        let withdrawnID = try #require(UUID(uuidString: withdrawn.enrollmentId))
        var steps: [RevocationProbe.Step] = []
        let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { sensor, checkSession in
            try checkSession()
            steps.append(.stop(sensor))
            if steps.count == 2 { throw RegistrationFailure.transport }
        })
        try await withReopenedJournal(for: captured, prepare: { journal in
            let snapshot = try ParticipantCollectionSnapshot(plans: plans, enrollmentIDs: plans.compactMap { UUID(uuidString: $0.enrollmentId) })
            try await journal.retainCollectionSnapshot(snapshot, replacing: journal.collectionState())
            let model = HealthDataModel(transport: .init(
                session: { fixture.session },
                run: { _, _ in .ready },
                stopCollection: { _, _ in
                    let stopped = try await journal.stopCollection(for: withdrawnID)
                    steps.append(.persist)
                    return stopped.snapshot
                },
                recording: recording
            ))
            await #expect(throws: RegistrationFailure.transport) {
                try await model.stopCollection(enrollmentId: withdrawn.enrollmentId, for: captured)
            }
            #expect(steps == [.persist, .stop(.pedometer)])
        }) { journal in
            let state = try await journal.collectionState()
            #expect(state.stoppedEnrollmentIDs == [withdrawnID])
            let active = try #require(try state.snapshot?.ongoing())
            #expect(active.permitsSensorKitAcquisition(sourceTypeIdentifier: sharedSensor))
            #expect(!active.permitsSensorKitAcquisition(sourceTypeIdentifier: withdrawnSensor))
            #expect(!active.permitsSensorKitAcquisition(sourceTypeIdentifier: "SRSensor.visits"))

            await runFailingCollectionPass(in: journal, recording: recording, fixture: fixture, failDiscovery: failDiscovery) {
                steps.append($0)
            }
            let expected: [RevocationProbe.Step] = [.persist, .stop(.pedometer), .stop(.pedometer), .discover]
            #expect(steps == (failDiscovery ? expected : expected + [.healthKit]))
            let afterFailure = try await journal.collectionState()
            #expect(afterFailure.stoppedEnrollmentIDs == [withdrawnID])
            #expect(try afterFailure.snapshot?.authorityFingerprint() == state.snapshot?.authorityFingerprint())
        }
    }

    private func runFailingCollectionPass(
        in journal: EventDeliveryJournal,
        recording: SensorDataConfiguration.Recording,
        fixture: Fixture,
        failDiscovery: Bool,
        record: @escaping (RevocationProbe.Step) -> Void
    ) async {
        fixture.refresh = { [weak fixture] captured in
            let (_, statuses) = try await HealthDataSession.runCollectionAdapters(
                .refreshPlans,
                journal: journal,
                recording: recording,
                authority: .init(
                    scope: journal.scope,
                    checkSession: {
                        try CollectionRefreshDeadline.check()
                        guard fixture?.session == captured else { throw CancellationError() }
                    },
                    discover: {
                        record(.discover)
                        if failDiscovery { throw RegistrationFailure.transport }
                        return true
                    },
                    makeClient: { throw RegistrationFailure.transport }
                ),
                adapters: { revoked in
                    #expect(!revoked)
                    record(.healthKit)
                    throw RegistrationFailure.transport
                }
            )
            return try #require(statuses.first)
        }
        defer { fixture.refresh = nil }
        let runtime = fixture.runtime()
        runtime.start()
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForOwner()
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .failed)
        await runtime.stop()
    }

    func sensorPlan(for tokens: [String], ended: Bool = false) throws -> Components.Schemas.ParticipantCollectionPlan {
        let now = Date.now
        let start = now.addingTimeInterval(-3_600)
        let end = ended ? now.addingTimeInterval(-1_800) : nil
        let requirements = try tokens.flatMap { token in
            let outputs = SensorKitCollectionCapabilities.outputs(for: token)
            try #require(!outputs.isEmpty)
            return outputs.map { output in
                Components.Schemas.CollectionPlanRequirement(
                    profile: output.profile, sourceTypeIdentifier: token, sourceKind: .participantApp, start: start, end: end
                )
            }
        }
        let window = Components.Schemas.ConsentCollectionWindow(
            consentId: UUID().uuidString, publicationId: UUID().uuidString, revision: 1, start: start, end: end, requirements: requirements
        )
        return .init(
            enrollmentId: UUID().uuidString,
            studyId: UUID().uuidString,
            title: .init([.enUS: "Sensor study"]),
            endsAt: end,
            stateVersion: 1,
            asOf: now,
            windows: [window],
            studyExecution: .active
        )
    }

    private func withReopenedJournal(
        for session: KeycloakSessionSnapshot,
        prepare: (EventDeliveryJournal) async throws -> Void,
        _ operation: (EventDeliveryJournal) async throws -> Void
    ) async throws {
        try await withPreparedJournal(for: session, prepare: prepare) { scope, url in
            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            do {
                try await operation(reopened)
            } catch {
                await reopened.close()
                throw error
            }
            await reopened.close()
        }
    }

    func withPreparedJournal(
        for session: KeycloakSessionSnapshot,
        prepare: (EventDeliveryJournal) async throws -> Void,
        _ operation: (EventDeliveryJournal.Scope, URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        var protected = directory
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try protected.setResourceValues(resources)
        #endif
        let scope = EventDeliveryJournal.Scope(
            backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject
        )
        let url = directory.appendingPathComponent("delivery.sqlite")
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew)
        do {
            try await prepare(journal)
        } catch {
            await journal.close()
            throw error
        }
        await journal.close()
        try await operation(scope, url)
    }

    private func retainRevocation(in journal: EventDeliveryJournal) async throws {
        let id = UUID()
        let localID = id.uuidString.lowercased()
        let sourceID = UUID().uuidString.lowercased()
        let scope = journal.scope
        let root = scope.backend + "/sources/" + sourceID
        let createdAt = Date(timeIntervalSince1970: 1_000)
        let setup = try await journal.createSource(
            localID: id, queryDefinition: SensorKitSourceDefinition().encoded()
        )
        try await journal.confirmSource(
            .init(
                source: .init(
                    id: sourceID,
                    keyID: localID,
                    keyEpoch: "1",
                    repositoryKind: .sensorkit,
                    repositoryScope: .init(system: root + "/repository", value: "sensorkit"),
                    kind: .participantApp,
                    eventIdentifierSystem: root + "/NamingSystem/grove-record-version-v0/" + localID + "/1",
                    identifierRoot: root,
                    participantIdentifier: .init(system: scope.issuer + "/trove/participants", value: UUID().uuidString.lowercased()),
                    createdAt: createdAt,
                    revokedAt: createdAt.addingTimeInterval(1)
                ),
                installation: .init(registrationID: localID, sourceID: sourceID, createdAt: createdAt)
            ),
            for: setup
        )
    }
}
