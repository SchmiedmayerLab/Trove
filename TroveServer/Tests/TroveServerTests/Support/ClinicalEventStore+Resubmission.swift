//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer


extension ClinicalEventStore {
    /// Submits a retained record again for other targets, as a device does for a study that joins later.
    @discardableResult
    func resubmit(
        _ eventID: UUID, sourceID: UUID, targets: [ClinicalEventTarget], installation: SourceInstallationProof
    ) async throws -> ClinicalEventReceipt {
        let event = try await database.transaction { try await StudyDataExportStore(database: $0).retainedEvent(id: eventID) }
        return try await accept(event, sourceID: sourceID, targets: targets, installation: installation)
    }
}
