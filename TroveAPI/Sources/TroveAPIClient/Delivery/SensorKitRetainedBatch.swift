//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// One immutable replay receipt and its durable journal progress metadata.
public struct SensorKitRetainedBatch: Sendable {
    public let rowID: Int64
    public let evidence: SensorKitBatchEvidence
    /// The consents in effect whenever the batch was staged. Empty for a batch that was never completely staged.
    public let stagedConsents: Set<UUID>
}
