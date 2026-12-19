//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// Grove FHIR contract used for new publications and full-validator admission.
public enum CollectionContract {
    /// Version declared by the guide packages.
    public static let version = CurrentCollectionContract.version

    /// Source commit used by the validator companion and guide build.
    public static let revision = CurrentCollectionContract.revision

    /// Previously published collection policies retain their original contract identity.
    public static func supportsPolicy(version policyVersion: String, revision policyRevision: String) -> Bool {
        if policyVersion == version, policyRevision == revision {
            return true
        }
        return switch (policyVersion, policyRevision) {
        case ("0.9.0", "805da4180ac1c42e8d5383a0e74d0f1e91a62a83"),
            ("0.9.0", "aa185b756bc707fdaf3d202fa69f8061df9c2d6d"),
            ("0.9.0", "8d5aada9d0c443f0feb0a373639d0ef98ad90897"):
            true
        default:
            false
        }
    }
}
