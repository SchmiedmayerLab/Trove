//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Darwin
import Foundation
import Observation


/// Fences a retained Keychain item across launches until its deletion succeeds.
@MainActor
@Observable
final class KeycloakSessionDeletion {
    private enum Pending {
        case credentials
        case markerCleanup
    }

    private let marker: URL
    @ObservationIgnored private var pending: Pending?
    private(set) var warning: KeycloakAccountError?

    init(marker: URL = URL.applicationSupportDirectory.appending(path: "keycloak-logout-pending")) {
        self.marker = marker
    }

    func blocksRestoration() throws -> Bool {
        if pending != nil {
            return true
        }
        return try markerExists()
    }

    /// Both initial restoration and the unlock observer use the launch generation.
    func shouldRestore(_ lifecycle: KeycloakSessionLifecycle, generation: UUID, delete: () throws -> Void) throws -> Bool {
        guard lifecycle.snapshot == nil else {
            return false
        }
        if try blocksRestoration() {
            lifecycle.finishRestorationWithoutSession(for: generation)
            try retryDeletion(delete: delete)
            return false
        }
        return lifecycle.generation == generation && lifecycle.restoration == .pending
    }

    func loadRetained<Value>(_ read: () throws -> Value?) throws -> Value? {
        guard try !blocksRestoration() else {
            return nil
        }
        return try read()
    }

    func discard(invalidate: () -> Void, delete: () throws -> Void) throws(KeycloakAccountError) {
        if pending == nil {
            pending = .credentials
        }
        let recorded = pending == .credentials && (try? recordMarker()) != nil
        invalidate()
        if pending == .credentials {
            do {
                try delete()
            } catch {
                let failure: KeycloakAccountError = recorded ? .logoutCleanupPending : .logoutNotPersisted
                warning = failure
                throw failure
            }
            // Subsequent retries only need the marker store.
            pending = .markerCleanup
        }
        do {
            if try markerExists() {
                // unlink cannot recursively remove a directory.
                guard unlink(marker.path) == 0 || errno == ENOENT else {
                    throw KeycloakAccountError.logoutCleanupPending
                }
            }
        } catch {
            warning = .logoutCleanupPending
            throw .logoutCleanupPending
        }
        pending = nil
        dismissWarning()
    }

    func dismissWarning() {
        warning = nil
    }

    func retryDeletion(delete: () throws -> Void) throws(KeycloakAccountError) {
        try discard(invalidate: {}, delete: delete)
    }

    private func markerExists() throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular, attributes[.size] as? Int == 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return true
        } catch let error as CocoaError where isMissing(error) {
            return false
        }
    }

    private func recordMarker() throws {
        guard try !markerExists() else {
            return
        }
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try Data().write(to: marker, options: [.atomic, .noFileProtection])
        #else
        try Data().write(to: marker, options: .atomic)
        #endif
    }

    private func isMissing(_ error: CocoaError) -> Bool {
        error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    }
}
