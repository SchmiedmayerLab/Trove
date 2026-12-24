//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPITypes


/// The measurement time every study requests for one kind of record.
///
/// Each study is compared on its own, so time that was read only for other studies is still missing for a study that
/// joined later. A new consent of the same study misses only the time that no earlier consent of that study covers,
/// because the study keeps the records it already received.
struct StudyCoverage {
    let ranges: [Range<Date>]
    private let studies: [(requested: [Range<Date>], known: [Range<Date>])]

    /// - Parameter known: The consents that were in effect when the records were last read.
    init(
        snapshot: ParticipantCollectionSnapshot, known: Set<UUID>, matches: (Components.Schemas.CollectionPlanRequirement) -> Bool
    ) {
        studies = snapshot.plans.map { plan in
            func ranges(_ windows: [Components.Schemas.ConsentCollectionWindow]) -> [Range<Date>] {
                Self.union(windows.flatMap(\.requirements).filter(matches).compactMap(Self.range))
            }
            return (ranges(plan.windows), ranges(plan.windows.filter { UUID(uuidString: $0.consentId).map(known.contains) == true }))
        }
        ranges = Self.union(studies.flatMap(\.requested))
    }

    /// The time inside `bounds` that at least one study requests and that `read` does not cover for it.
    func missing(in bounds: Range<Date>, read: [Range<Date>]) -> [Range<Date>] {
        Self.union(studies.flatMap { study in
            let covered = Self.union(study.known.flatMap { known in read.compactMap { Self.intersection(known, $0) } })
            return Self.subtract(covered, from: study.requested.compactMap { Self.intersection($0, bounds) })
        })
    }
}


extension StudyCoverage {
    static func union(_ ranges: [Range<Date>]) -> [Range<Date>] {
        var result: [Range<Date>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    private static func range(_ requirement: Components.Schemas.CollectionPlanRequirement) -> Range<Date>? {
        let upper = requirement.end ?? Date(timeIntervalSince1970: .infinity)
        return requirement.start < upper ? requirement.start..<upper : nil
    }

    private static func intersection(_ first: Range<Date>, _ second: Range<Date>) -> Range<Date>? {
        let lower = max(first.lowerBound, second.lowerBound), upper = min(first.upperBound, second.upperBound)
        return lower < upper ? lower..<upper : nil
    }

    private static func subtract(_ covered: [Range<Date>], from desired: [Range<Date>]) -> [Range<Date>] {
        var result: [Range<Date>] = []
        for range in desired {
            var next = range.lowerBound
            for existing in covered where existing.upperBound > next && existing.lowerBound < range.upperBound {
                if existing.lowerBound > next { result.append(next..<min(existing.lowerBound, range.upperBound)) }
                next = max(next, existing.upperBound)
                if next >= range.upperBound { break }
            }
            if next < range.upperBound { result.append(next..<range.upperBound) }
        }
        return result
    }
}
