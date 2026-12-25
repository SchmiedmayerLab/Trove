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


@MainActor
struct KeycloakSessionDeletionTests {
    private enum DeletionError: Error { case protectedDataUnavailable }

    private static func temporaryMarker() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "logout-marker")
    }

    @Test
    func coldLaunchBlocksStaleSessionAfterFailedDeletion() throws {
        let marker = Self.temporaryMarker()
        defer { try? FileManager.default.removeItem(at: marker.deletingLastPathComponent()) }
        let lifecycle = KeycloakSessionLifecycle()
        let issuer = try #require(URL(string: "https://example.invalid"))
        try lifecycle.install(subject: "test-participant", issuer: issuer, for: lifecycle.generation)
        let previous = try #require(lifecycle.snapshot)
        var retained: String? = "old-session-and-confirmation"
        var reads = 0
        func readRetained() -> String? {
            reads += 1
            return retained
        }

        #expect(throws: KeycloakAccountError.logoutCleanupPending) {
            try KeycloakSessionDeletion(marker: marker).discard(invalidate: { lifecycle.invalidate() }, delete: {
                #expect(lifecycle.snapshot == nil)
                #expect(throws: CancellationError.self) { try lifecycle.validate(previous) }
                // A launch interrupted before Keychain deletion must also stay signed out.
                #expect(try KeycloakSessionDeletion(marker: marker).blocksRestoration())
                throw DeletionError.protectedDataUnavailable
            })
        }

        let coldLaunch = KeycloakSessionDeletion(marker: marker)
        #expect(retained == "old-session-and-confirmation")
        #expect(try coldLaunch.loadRetained(readRetained) == nil)
        #expect(reads == 0)
        let launch = KeycloakSessionLifecycle()
        #expect(throws: KeycloakAccountError.logoutCleanupPending) {
            try coldLaunch.shouldRestore(launch, generation: launch.generation) { throw DeletionError.protectedDataUnavailable }
        }
        #expect(launch.restoration == .unavailable)
        #expect(coldLaunch.warning == .logoutCleanupPending)
        #expect(try coldLaunch.blocksRestoration())

        // The protected-data retry drains deletion first. A later sign-in can
        // write a new item after this point, even for the same account.
        try coldLaunch.retryDeletion {
            retained = nil
            let markerExists = try KeycloakSessionDeletion(marker: marker).blocksRestoration()
            #expect(markerExists)
        }
        #expect(coldLaunch.warning == nil)
        #expect(try KeycloakSessionDeletion(marker: marker).loadRetained(readRetained) == nil)
        #expect(reads == 1)

        retained = "new-session"
        #expect(try KeycloakSessionDeletion(marker: marker).loadRetained(readRetained) == "new-session")
    }

    @Test
    func inMemoryRetryRecordsMarkerWhenStorageBecomesAvailable() throws {
        let marker = Self.temporaryMarker()
        let parent = marker.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data().write(to: parent)
        let deletion = KeycloakSessionDeletion(marker: marker)

        let lifecycle = KeycloakSessionLifecycle()
        let launch = lifecycle.generation
        let issuer = try #require(URL(string: "https://example.invalid"))
        try lifecycle.install(subject: "test-participant", issuer: issuer, for: launch, restoring: true)
        #expect(throws: KeycloakAccountError.logoutNotPersisted) {
            try deletion.discard(invalidate: { lifecycle.invalidate() }, delete: {
                #expect(lifecycle.snapshot == nil)
                #expect(lifecycle.generation != launch)
                throw DeletionError.protectedDataUnavailable
            })
        }
        #expect(try deletion.blocksRestoration())
        #expect(deletion.warning == .logoutNotPersisted)

        try FileManager.default.removeItem(at: parent)
        // Simulate termination before the live instance can retry either store.
        let relaunched = KeycloakSessionDeletion(marker: marker)
        #expect(try relaunched.loadRetained { "old-session-and-confirmation" } == "old-session-and-confirmation")

        #expect(throws: KeycloakAccountError.logoutCleanupPending) {
            try deletion.shouldRestore(lifecycle, generation: launch) { throw DeletionError.protectedDataUnavailable }
        }
        #expect(deletion.warning == .logoutCleanupPending)
        #expect(try KeycloakSessionDeletion(marker: marker).blocksRestoration())
        deletion.dismissWarning()
        #expect(deletion.warning == nil)
        #expect(try deletion.blocksRestoration())
        var deleted = false
        #expect(try !deletion.shouldRestore(lifecycle, generation: launch) { deleted = true })
        #expect(deleted)
        #expect(deletion.warning == nil)
        #expect(try !deletion.blocksRestoration())
    }

    @Test
    func unexpectedMarkerDirectorySurvivesLogoutAndRetry() throws {
        let marker = Self.temporaryMarker()
        defer { try? FileManager.default.removeItem(at: marker.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        let sentinel = marker.appending(path: "keep")
        let contents = Data([17])
        try contents.write(to: sentinel)

        let deletion = KeycloakSessionDeletion(marker: marker)
        var retained: String? = "session"
        #expect(throws: KeycloakAccountError.logoutCleanupPending) {
            try deletion.discard(invalidate: {}, delete: { retained = nil })
        }
        #expect(retained == nil)
        #expect(deletion.warning == .logoutCleanupPending)
        #expect(try deletion.blocksRestoration())
        var deleteCalls = 0
        #expect(throws: KeycloakAccountError.logoutCleanupPending) {
            try deletion.retryDeletion {
                deleteCalls += 1
                throw DeletionError.protectedDataUnavailable
            }
        }
        #expect(deleteCalls == 0)
        #expect(deletion.warning == .logoutCleanupPending)
        #expect(try deletion.blocksRestoration())
        #expect(try Data(contentsOf: sentinel) == contents)
        let coldLaunch = KeycloakSessionDeletion(marker: marker)
        #expect(throws: CocoaError.self) {
            try coldLaunch.loadRetained {
                Issue.record("Read with an unexpected marker directory")
                return retained
            }
        }
    }

    @Test
    func unlockWithMarkerDoesNotDeleteReplacementSession() throws {
        let marker = Self.temporaryMarker()
        defer { try? FileManager.default.removeItem(at: marker.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker)
        let deletion = KeycloakSessionDeletion(marker: marker)
        let lifecycle = KeycloakSessionLifecycle()
        let launch = lifecycle.generation
        lifecycle.invalidate()
        let issuer = try #require(URL(string: "https://example.invalid"))
        try lifecycle.install(subject: "replacement", issuer: issuer, for: lifecycle.generation)
        let replacement = try #require(lifecycle.snapshot)

        let restore = try deletion.shouldRestore(lifecycle, generation: launch) {
            Issue.record("Unlock attempted to delete the replacement session")
        }
        #expect(!restore)
        #expect(lifecycle.snapshot == replacement)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }
}
