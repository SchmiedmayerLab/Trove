//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// Grove FHIR contract used for new publications and full-validator admission.
public enum CollectionContract {
    private static let snapshotRevision = "aa185b756bc707fdaf3d202fa69f8061df9c2d6d"

    /// Version declared by the guide packages.
    public static let version = "0.9.0"

    /// Source commit used by the validator companion and guide build.
    public static let revision = snapshotRevision

    /// Previously published collection policies retain their original contract identity.
    public static func supportsPolicy(version: String, revision: String) -> Bool {
        switch (version, revision) {
        case ("0.9.0", "805da4180ac1c42e8d5383a0e74d0f1e91a62a83"), ("0.9.0", snapshotRevision):
            true
        default:
            false
        }
    }
}
