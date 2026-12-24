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
import UIKit


extension CollectionRefreshRuntimeTests {
    @Test(arguments: [false, true])
    func delayedUnlockAndObsoleteBrowserCannotClaimTheReplacementSession(sameAccount: Bool) async throws {
        let fixture = try Fixture()
        try await fixture.confirmRegistrationBeforeColdLaunch()
        let previous = try #require(fixture.session)
        fixture.beginRetainedRestoration()
        fixture.session = nil
        let runtime = fixture.runtime()
        runtime.start()
        let wake = Task { await runtime.receiveTestNotification(Fixture.wake) }
        await fixture.waitForWake()

        let lifecycle = fixture.lifecycle
        let launch = lifecycle.generation
        let marker = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "marker")
        defer { try? FileManager.default.removeItem(at: marker.deletingLastPathComponent()) }
        let deletion = KeycloakSessionDeletion(marker: marker)
        func startSignIn() throws {
            try deletion.discard(invalidate: { lifecycle.invalidate() }, delete: { fixture.owner = nil })
        }
        try startSignIn()
        let first = lifecycle.generation
        var cancelledBrowsers: [Int] = []
        lifecycle.cancelAuthorization = { cancelledBrowsers.append(1) }
        try startSignIn()
        let second = lifecycle.generation
        lifecycle.cancelAuthorization = { cancelledBrowsers.append(2) }

        // Deliver the first browser's result while the replacement browser is active.
        #expect(throws: CancellationError.self) {
            try lifecycle.install(subject: previous.subject, issuer: previous.issuer, for: first)
        }
        #expect(lifecycle.cancelAuthorization != nil)
        try deliverStaleUnlock(deletion, lifecycle: lifecycle, launch: launch)
        let interactive = sameAccount ? previous : try Fixture.snapshot()
        try lifecycle.install(subject: interactive.subject, issuer: interactive.issuer, for: second)
        fixture.session = lifecycle.snapshot
        #expect(lifecycle.cancelAuthorization == nil)
        #expect(cancelledBrowsers == [1])
        try deliverStaleUnlock(deletion, lifecycle: lifecycle, launch: launch)
        #expect(fixture.owner == nil)
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .noData)
        runtime.receiveUpdatedDeviceToken(Fixture.device)
        await fixture.waitForUpload()
        await fixture.waitForOwner()
        #expect(await wake.value == .noData)
        #expect(fixture.readSessions.isEmpty)
        #expect(await runtime.receiveTestNotification(Fixture.wake) == .newData)
        #expect(fixture.readSessions.map(\.generation) == [second])
        await runtime.stop()
    }

    private func deliverStaleUnlock(_ deletion: KeycloakSessionDeletion, lifecycle: KeycloakSessionLifecycle, launch: UUID) throws {
        let restore = try deletion.shouldRestore(lifecycle, generation: launch) {
            Issue.record("Unlock attempted to delete the replacement session")
        }
        #expect(!restore)
    }
}
