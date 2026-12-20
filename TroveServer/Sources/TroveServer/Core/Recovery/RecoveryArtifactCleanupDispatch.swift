// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Returned solely by the independent operator authority after verifying its authorization and the exact external fence.
struct RecoveryArtifactCleanupQuiescence: Sendable {
    let dispatch: RecoveryArtifactCleanupDispatch
    let operatorActor: AuditActor
    let approvalID: UUID
    let evidenceDigest: Data
}


/// The production composition root must supply an independent authority that binds the writer and object to their actual
/// workload, credentials and storage destination, and verifies that no accepted request can still arrive or finish.
/// That exclusion must remain enforced through reconciliation. An absent object, expired lease or returned error cannot establish quiescence.
/// No runtime implementation is provisioned here.
protocol RecoveryArtifactCleanupAuthority: Sendable {
    func authorizeAndVerifyQuiescence(of dispatch: RecoveryArtifactCleanupDispatch) async throws -> RecoveryArtifactCleanupQuiescence
}


/// The committed authorization for one external deletion callback. The original tombstone and scheduling claim are immutable.
struct RecoveryArtifactCleanupDispatch: Codable, Equatable, Sendable {
    let id: UUID
    let writer: RecoveryJournalBinding
    let operationID: UUID
    let resultDigest: Data
    let request: RecoveryArtifactDiscard
    let objectKey: String
    let lease: Int64
    let previousDelete: Int64?

    init(id: UUID, claim: ArtifactStore.JournaledCleanupClaim) throws {
        self.id = id
        writer = claim.writer
        operationID = claim.result.operationID
        resultDigest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(claim.result))
        request = claim.request
        objectKey = claim.reference.key
        lease = claim.lease
        previousDelete = claim.previousDelete
    }
}
