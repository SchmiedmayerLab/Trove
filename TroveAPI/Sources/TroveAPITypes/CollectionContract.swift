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

    /// Collection policies are supported only with the current contract identity.
    public static func supportsPolicy(version policyVersion: String, revision policyRevision: String) -> Bool {
        policyVersion == version && policyRevision == revision
    }
}
