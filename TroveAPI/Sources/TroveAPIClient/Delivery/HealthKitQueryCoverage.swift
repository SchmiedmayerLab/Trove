//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPITypes


/// Coverage is independent for each anchored stream, including workout routes. Query predicates alone cannot establish
/// coverage: an old cursor may have advanced past records that were not yet authorized.
struct HealthKitQueryCoverage {
    let stream: HealthKitQueryDefinition.Stream
    let consentIDs: Set<UUID>
    private let studies: StudyCoverage

    var ranges: [Range<Date>] { studies.ranges }

    init(stream: HealthKitQueryDefinition.Stream, snapshot: ParticipantCollectionSnapshot, reconciled: Set<UUID>) {
        self.stream = stream
        consentIDs = snapshot.acceptedConsents
        studies = StudyCoverage(snapshot: snapshot, known: reconciled, matches: stream.includes)
    }

    func includes(_ definition: HealthKitQueryDefinition) -> Bool {
        definition.stream == stream && ranges.contains {
            $0.lowerBound < (definition.end ?? Date(timeIntervalSince1970: .infinity)) && $0.upperBound > definition.start
        }
    }

    func missing(before cutoff: Date, queries: [HealthKitQueryDefinition]) -> [Range<Date>] {
        let predicates = StudyCoverage.union(queries.compactMap { query -> Range<Date>? in
            guard query.stream == stream else {
                return nil
            }
            let upper = min(query.end ?? cutoff, cutoff)
            return query.start < upper ? query.start..<upper : nil
        })
        return studies.missing(in: Date(timeIntervalSince1970: -.infinity)..<cutoff, read: predicates)
    }
}
