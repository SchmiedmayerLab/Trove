//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveProviderFHIR
import TroveAPITypes


/// Current, exact consent purposes for one account connection. Windows are never widened across gaps.
struct ProviderDemand: Sendable {
    /// One kind of measurement from one source token.
    struct Stream: Hashable, Comparable {
        let sourceToken: String
        let profile: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.sourceToken, lhs.profile) < (rhs.sourceToken, rhs.profile)
        }
    }

    let consentID: UUID
    let sourceToken: String
    let profile: String
    let start: Date
    /// The consented end, or the latest representable time for an open window. `asOf` bounds what a query may accept.
    let end: Date
    var asOf: Date

    var stream: Stream { .init(sourceToken: sourceToken, profile: profile) }

    init(
        consentID: UUID,
        sourceToken: String,
        profile: String,
        start: Date,
        end: Date,
        asOf: Date = .distantFuture
    ) throws {
        let codec = TroveDateTranscoder()
        self.consentID = consentID
        self.sourceToken = sourceToken
        self.profile = profile
        self.start = try codec.decode(codec.encode(start))
        self.end = try codec.decode(codec.encode(end))
        self.asOf = try codec.decode(codec.encode(asOf))
        guard self.start < self.end else { throw ProviderFailure.invalidConfiguration }
    }

    func contains(_ output: ClinicalGrantStore.Output) throws -> Bool {
        try output.sourceTypeIdentifier == sourceToken && output.profile == profile
            && output.measurementBounds.includes(windowStart: start, windowEnd: end, asOf: asOf)
    }

    /// Whether the consented window contains a measurement time, whatever the cutoff of the current query.
    func covers(_ date: Date) -> Bool {
        (start..<end).contains(date)
    }

    func narrowed(to window: Range<Date>) throws -> Self {
        try .init(
            consentID: consentID,
            sourceToken: sourceToken,
            profile: profile,
            start: window.lowerBound,
            end: window.upperBound,
            asOf: asOf
        )
    }
}


enum ProviderDemandStore {
    static let maximumDemands = 2048

    /// Every consented window of the registration's source tokens until the study closes its data collection or the
    /// participant withdraws. An enrollment that ended keeps its windows, which end with it, so late data and corrections arrive.
    /// The caller holds participant → registration locks before any enrollment lock. A consent can commit while this waits
    /// for an enrollment lock, so each enrollment is read at a time taken under its lock, and never before `now`.
    static func load(
        participantID: UUID, registration: ProviderRegistration, now: Date, on database: any Database
    ) async throws -> [ProviderDemand] {
        guard database.inTransaction else { throw ProviderFailure.fenced }
        let profiles = profiles(registration)
        let rows = try await Enrollment.query(on: database)
            .filter(\.$participant.$id == participantID)
            .range(..<(maximumDemands + 1))
            .all()
        guard rows.count <= maximumDemands else { throw ProviderFailure.capacityExceeded }
        let ids = try rows.map { try $0.requireID() }.sorted { $0.uuidString < $1.uuidString }
        let repository = ConsentRepository(database: database)
        var result: [ProviderDemand] = []
        for id in ids {
            let enrollment = try await repository.lockEnrollment(id: id, on: database)
            let asOf = max(now, Date())
            guard enrollment.withdrawnAt == nil,
                  try await StudyLifecycle.current(studyID: enrollment.$study.id, on: database).collectsData else { continue }
            let timeline = try await ConsentCollectionTimeline.load(enrollment: enrollment, on: database, asOf: asOf)
            for window in timeline {
                let acceptance = window.acceptance
                guard let publication = try await PublishedStudy.find(acceptance.publicationID, on: database),
                      publication.$study.id == enrollment.$study.id, publication.revision == acceptance.revision else {
                    throw ProviderFailure.unavailable
                }
                let requirements = try publication.collectionPolicy.resolvedRequirements(
                    studyID: enrollment.$study.id,
                    revision: acceptance.revision,
                    acceptedAt: acceptance.acceptedAt,
                    scope: acceptance.collectionScope,
                    adoptionEnd: window.end
                )
                for requirement in requirements
                where requirement.sourceKind == .serverWorker && requirement.providerRegistrationID == registration.id
                    && requirement.start < min(requirement.end ?? asOf, asOf) {
                    guard let admitted = profiles[requirement.sourceTypeIdentifier] else { continue }
                    guard admitted.contains(requirement.profile) else { throw ProviderFailure.scopeLost }
                    result.append(try demand(requirement, consentID: acceptance.consentID, asOf: asOf))
                }
            }
            guard result.count <= maximumDemands else { throw ProviderFailure.capacityExceeded }
        }
        return result
    }

    private static func profiles(_ registration: ProviderRegistration) -> [String: Set<String>] {
        ProviderCapabilities.sources(for: registration.provider.converter)
            .filter { registration.sourceTokens.contains($0.token) }
            .reduce(into: [:]) { $0[$1.token] = Set($1.outputProfiles.compactMap { $0.value?.url.absoluteString }) }
    }

    static func demand(
        _ requirement: PublishedCollectionPolicy.ResolvedRequirement, consentID: UUID, asOf: Date
    ) throws -> ProviderDemand {
        try .init(
            consentID: consentID,
            sourceToken: requirement.sourceTypeIdentifier,
            profile: requirement.profile,
            start: requirement.start,
            end: requirement.end ?? CollectionMeasurementWindow.latest,
            asOf: asOf
        )
    }

    static func targets(for outputs: [ClinicalGrantStore.Output], demands: [ProviderDemand]) throws -> [ClinicalEventTarget] {
        var selected: [UUID: Set<String>] = [:]
        for output in outputs {
            let matching = try demands.filter { try $0.contains(output) }
            guard !matching.isEmpty else { throw ProviderFailure.scopeLost }
            for demand in matching { selected[demand.consentID, default: []].insert(output.fullURL) }
        }
        return selected.keys.sorted { $0.uuidString < $1.uuidString }.map {
            .init(consentID: $0, outputFullURLs: selected[$0, default: []].sorted())
        }
    }

    /// Fetching one merged interval does not authorize fields outside its individual demand windows.
    static func windows(_ demands: [ProviderDemand]) -> [Range<Date>] {
        let sorted = demands.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var result: [Range<Date>] = []
        for demand in sorted {
            if let previous = result.last, demand.start <= previous.upperBound {
                result[result.count - 1] = previous.lowerBound..<max(previous.upperBound, demand.end)
            } else {
                result.append(demand.start..<demand.end)
            }
        }
        return result
    }
}
