//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


extension Components.Schemas.CollectionOmission {
    /// Binds a closure refusal to the source, omission and exact submitted consent set.
    public func closureBinding(sourceID: UUID) -> String {
        let targets = consentIds.map { $0.lowercased() }.sorted().joined(separator: ",")
        return "urn:trove:omission-closure:\(sourceID.uuidString.lowercased()):\(omissionId.lowercased()):\(targets)"
    }

    /// Per-member closure binds the refusal to its source, omission and exact attempted target set.
    public func allTargetsClosedProblem(sourceID: UUID) -> Components.Schemas.ProblemDetails {
        .init(
            title: "Data Collection Closed",
            status: 410,
            detail: "Collection has closed for every requested consent.",
            omissionClosure: closureBinding(sourceID: sourceID)
        )
    }
}
