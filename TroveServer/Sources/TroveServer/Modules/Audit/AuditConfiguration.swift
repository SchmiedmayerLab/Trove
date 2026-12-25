//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// Deployment-supplied revision, never request metadata or an invented build identity.
struct AuditConfiguration: Sendable {
    enum Failure: Error { case invalidRevision }

    let applicationRevision: String?

    init(applicationRevision: String?) throws {
        if let applicationRevision {
            guard (1...128).contains(applicationRevision.utf8.count),
                  applicationRevision.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                          || [UInt8(45), 46, 47, 58, 95].contains($0)
                  }) else { throw Failure.invalidRevision }
        }
        self.applicationRevision = applicationRevision
    }
}


extension AuditEvent.Context {
    /// The cleanup service is the actor; a shell invocation does not establish a human initiator.
    static func artifactCleanup(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "artifact-cleanup"),
            applicationRevision: configuration?.applicationRevision
        )
    }

    /// The development seed command is the actor; a shell invocation does not establish a human initiator.
    static func developmentSeed(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "development-seed"),
            applicationRevision: configuration?.applicationRevision
        )
    }

    /// The server provisions the teams that the deployment names; no person initiates it.
    static func initialTeams(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "initial-teams"),
            applicationRevision: configuration?.applicationRevision
        )
    }

    /// The database operator's provisioning command applies the deployment's inference configuration; no person
    /// initiates it.
    static func inferenceProvisioning(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "inference-provisioning"),
            applicationRevision: configuration?.applicationRevision
        )
    }

    /// The database operator's `restore reconcile` command is the actor. `RestoreOperator` names who initiated it.
    static func restoreReconciliation(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "restore-reconciliation"),
            applicationRevision: configuration?.applicationRevision
        )
    }

    /// The operator command is the actor; a shell invocation does not establish a human initiator.
    static func retractionReversal(configuration: AuditConfiguration? = nil) -> Self {
        .init(
            actor: .init(issuer: "urn:trove:system", subject: "retraction-reversal"),
            applicationRevision: configuration?.applicationRevision
        )
    }
}
