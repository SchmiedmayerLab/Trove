// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import X509


struct CertificatePublicationSite: Equatable, Sendable {
    let arn: String
    let environment: String
    let hostname: String

    static func validHostname(_ hostname: String) -> Bool {
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && labels.first != "tlsrehearsal" && hostname.utf8.count <= 253 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
}


protocol CertificatePublicationStore: Sendable {
    var site: CertificatePublicationSite { get }
    func history() async throws -> CertificateHistory
    func read(version: String, stage: String) async throws -> PublishedCertificate
    func stage(_ pair: PublishedCertificate, candidate: CertificateCandidate) async throws
    func promote(version: String, replacing predecessor: String) async throws
    func clearCandidate(_ candidate: CertificateCandidate) async throws
}


struct CertificateCandidate: Hashable, Sendable {
    private static let prefix = "TROVECANDIDATE-"
    private static let initial = "first-use"

    let version: String
    let predecessor: String?

    var label: String {
        Self.prefix + (predecessor ?? Self.initial) + "." + version
    }

    init(version: String, predecessor: String?) {
        self.version = version
        self.predecessor = predecessor
    }

    init(label: String, version: String) throws {
        guard label.hasPrefix(Self.prefix), CertificateHistory.validVersion(version) else {
            throw CertificatePublisher.Failure.uncertainHistory
        }
        let parts = label.dropFirst(Self.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == version,
              parts[0] == Self.initial || CertificateHistory.validVersion(String(parts[0])) else {
            throw CertificatePublisher.Failure.uncertainHistory
        }
        self.version = version
        predecessor = parts[0] == Self.initial ? nil : String(parts[0])
        guard predecessor != version else { throw CertificatePublisher.Failure.uncertainHistory }
    }
}


struct CertificateHistory: Equatable, Sendable {
    static let currentLabel = "AWSCURRENT"
    static let previousLabel = "AWSPREVIOUS"

    let current: String?
    let previous: String?
    let candidates: Set<CertificateCandidate>
    let creationDates: [String: Date]

    var versions: Set<String> { Set(creationDates.keys) }

    static func validVersion(_ version: String) -> Bool {
        (32...64).contains(version.utf8.count) && version.utf8.allSatisfy {
            $0 == 45 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    func candidate(version: String) -> CertificateCandidate? {
        candidates.first { $0.version == version }
    }
}


/// The independently authorized environment generation identifies one active cluster and its one serving Secret.
struct CertificateServingBinding: Equatable, Sendable {
    let site: CertificatePublicationSite
    let generation: String
    let clusterUID: String
    let namespace: String
    let secretName: String
}


enum CertificateServingAuthority: Equatable, Sendable {
    case initialCreation
    case registered(uid: String)

    func matches(_ snapshot: ServingCertificateSnapshot?) -> Bool {
        switch (self, snapshot) {
        case (.initialCreation, nil):
            return true
        case let (.registered(uid), .some(snapshot)):
            return !uid.isEmpty && snapshot.uid == uid
        default:
            return false
        }
    }
}


/// Explicit maintenance can retire an abandoned candidate of the still-current predecessor only after its
/// writers have been independently and durably fenced, including in-flight AWS writes. The fence must
/// prevent resumption/restaging of this candidate, reconcile any accepted or uncertain promotion, and survive
/// an interrupted cleanup. A time limit or an
/// unverified caller declaration is insufficient. The implementation is supplied by the deployment adapter.
protocol CertificateCandidateRetirementAuthority: Sendable {
    func fenceAbandoned(_ candidate: CertificateCandidate, for binding: CertificateServingBinding) async throws
}


/// The adapter authenticates the exact binding against the active environment authority. Every snapshot and install
/// must enforce it, including cluster identity and the recorded serving Secret identity. On retirement or replacement,
/// the old cluster and writers must be fenced, including in-flight AWS writes, before the new binding is admitted.
/// An absent target is authorized only for initial creation in that binding; deletion or recreation requires independent
/// authorization and fencing. Unknown identity fails closed.
///
/// Snapshot must be a consistent read. Installation is create-only for an authorized absent target, or an atomic update
/// conditional on the prior UID and resourceVersion. An absent target is never inferred from an unavailable read.
/// UID and resourceVersion cannot be reused to satisfy stale writes. Resource versions are opaque Kubernetes values.
/// The authority must pin the UID independently of the Secret data and register the new UID on authorized creation.
protocol CertificateServingTarget: Sendable {
    func verifyActive(_ binding: CertificateServingBinding) async throws -> CertificateServingAuthority
    func snapshot(for binding: CertificateServingBinding) async throws -> ServingCertificateSnapshot?
    func install(
        _ confirmed: CertificatePublisher.Confirmed, replacing snapshot: ServingCertificateSnapshot?, for binding: CertificateServingBinding
    ) async throws
}


struct ServingCertificateSnapshot: Equatable, Sendable {
    let binding: CertificateServingBinding
    let uid: String
    let resourceVersion: String
    let version: String
    let pair: PublishedCertificate

    func matches(_ confirmed: CertificatePublisher.Confirmed) -> Bool {
        binding == confirmed.binding && version == confirmed.version && pair == confirmed.pair
    }
}


struct CertificatePublisher: Sendable {
    enum Failure: Error {
        case invalidConfiguration
        case invalidIdentity
        case uncertainHistory
        case conflict
        case unconfirmed
        case missingServingAdapter
        case refusedRedirect
        case requestTooLarge
        case streamingRequest
    }

    enum Authorization: Sendable {
        case firstUse
        case replacing(String)

        var predecessor: String? {
            if case let .replacing(version) = self {
                return version
            }
            return nil
        }
    }

    /// The serving adapter only accepts material confirmed in AWSCURRENT by the publisher.
    struct Confirmed: Sendable {
        let binding: CertificateServingBinding
        let version: String
        let pair: PublishedCertificate
        fileprivate let validity: PublishedCertificate.Validity

        fileprivate init(binding: CertificateServingBinding, version: String, pair: PublishedCertificate, validity: PublishedCertificate.Validity) {
            self.binding = binding
            self.version = version
            self.pair = pair
            self.validity = validity
        }
    }

    private struct ExpectedPublication {
        let predecessor: String?
        let pair: PublishedCertificate
    }

    private let store: any CertificatePublicationStore
    private let target: any CertificateServingTarget
    private let binding: CertificateServingBinding
    private let roots: CertificateStore

    init(
        store: any CertificatePublicationStore,
        target: any CertificateServingTarget,
        binding: CertificateServingBinding,
        roots: CertificateStore = .systemTrustRoots
    ) throws {
        guard binding.site == store.site, CertificatePublicationSite.validHostname(store.site.hostname),
              !binding.generation.isEmpty, !binding.clusterUID.isEmpty,
              binding.namespace == "trove", binding.secretName == "trove-main-tls-secret" else { throw Failure.invalidConfiguration }
        self.store = store
        self.target = target
        self.binding = binding
        self.roots = roots
    }

    /// Every renewal requires the previous durable version to be serving. The AWS predecessor condition then
    /// serializes competing promotions while AWSCURRENT remains intact. No later promotion can advance before
    /// the winning handoff, which changes the serving resourceVersion and invalidates older replacements.
    /// All writes must follow this protocol for the same active binding; first use is the empty-store exception.
    func publish(_ issued: PublishedCertificate, authorization: Authorization) async throws -> String {
        _ = try await target.verifyActive(binding)
        let validity = try await issued.validate(hostname: binding.site.hostname, roots: roots)
        let preceding = authorization.predecessor
        guard preceding.map(CertificateHistory.validVersion) ?? true else { throw Failure.invalidConfiguration }
        let version = requestVersion(issued, predecessor: preceding)
        let candidate = CertificateCandidate(version: version, predecessor: preceding)
        let history = try await store.history()
        if history.current == version {
            return try await finish(issued, version: version, preceding: preceding)
        }
        guard history.current == preceding else { throw Failure.conflict }
        if history.candidates.contains(candidate) {
            // Once an exact candidate exists, resume without staging again, even if its predecessor has since expired.
            return try await promoteStaged(issued, candidate: candidate, validity: validity)
        }
        if let preceding {
            // Resume an interrupted handoff before permitting the next promotion.
            let old = try await handoff(version: preceding, allowAbsent: false)
            _ = try await reconcileCandidates(serving: old)
            if old.pair == issued {
                return preceding
            }
            guard validity.advances(old.validity) else { throw Failure.conflict }
        } else {
            try await requireFirstUse(history: history)
        }

        try await stage(issued, candidate: candidate)
        return try await promoteStaged(issued, candidate: candidate, validity: validity)
    }

    /// Bootstrap a separately authorized active target using the independently pinned durable version.
    @discardableResult
    func restore(version: String) async throws -> String {
        guard CertificateHistory.validVersion(version) else { throw Failure.invalidConfiguration }
        let serving = try await handoff(version: version, allowAbsent: true)
        _ = try await reconcileCandidates(serving: serving)
        return version
    }

    private func requireFirstUse(history: CertificateHistory) async throws {
        guard history.current == nil, history.previous == nil, history.versions.isEmpty,
              history.candidates.isEmpty, try await snapshot() == nil else { throw Failure.conflict }
    }

    private func stage(_ pair: PublishedCertificate, candidate: CertificateCandidate) async throws {
        let history = try await store.history()
        let version = candidate.version
        let preceding = candidate.predecessor
        if history.current == version || history.candidates.contains(candidate) {
            return
        }
        guard history.current == preceding, !history.versions.contains(version) else { throw Failure.conflict }
        if let preceding {
            try await requireLiveServingPredecessor(preceding)
        } else {
            try await requireFirstUse(history: history)
            guard try await target.verifyActive(binding) == .initialCreation else { throw Failure.conflict }
        }
        // AWS automatically attaches AWSCURRENT to the first value, even with a custom label.
        // promoteStaged confirms the exact result, including a lost acknowledgement.
        try await attemptWrite { try await store.stage(pair, candidate: candidate) }
    }

    private func requireLiveServingPredecessor(_ preceding: String) async throws {
        let current = try await confirmed(version: preceding)
        guard let serving = try await snapshot(), serving.matches(current),
              try await target.verifyActive(binding) == .registered(uid: serving.uid), current.validity.isCurrent else {
            throw Failure.conflict
        }
    }

    private func promoteStaged(
        _ pair: PublishedCertificate, candidate: CertificateCandidate, validity: PublishedCertificate.Validity
    ) async throws -> String {
        let history = try await store.history()
        let version = candidate.version
        let preceding = candidate.predecessor
        if history.current == version {
            return try await finish(pair, version: version, preceding: preceding)
        }
        guard let preceding, history.current == preceding, history.candidates.contains(candidate),
              let stagedAt = history.creationDates[version], let predecessorCreated = history.creationDates[preceding],
              predecessorCreated <= stagedAt, requestVersion(pair, predecessor: preceding) == version,
              try await store.read(version: version, stage: candidate.label) == pair else { throw Failure.unconfirmed }

        // AWS recorded the candidate while the exact predecessor was serving. Its trust and validity at that
        // creation time authorize only this immutable candidate; creating a fresh candidate still requires current validity.
        let previousPair = try await store.read(version: preceding, stage: CertificateHistory.currentLabel)
        let previous = try await previousPair.validatePredecessor(hostname: binding.site.hostname, roots: roots, successorCreated: stagedAt)
        guard validity.advances(previous), let serving = try await snapshot(),
              serving.version == preceding, serving.pair == previousPair else { throw Failure.conflict }
        try checkCurrentCandidate(history: history, version: preceding, pair: previousPair)
        let latest = try await store.history()
        guard latest.current == preceding, latest.previous == history.previous, latest.candidates.contains(candidate),
              latest.creationDates[version] == stagedAt, latest.creationDates[preceding] == predecessorCreated else { throw Failure.conflict }
        try checkCurrentCandidate(history: latest, version: preceding, pair: previousPair)
        guard try await target.verifyActive(binding) == .registered(uid: serving.uid), validity.isCurrent else { throw Failure.conflict }
        // Only the expected predecessor can advance. The candidate version and stage were read back above.
        try await attemptWrite { try await store.promote(version: version, replacing: preceding) }
        return try await finish(pair, version: version, preceding: preceding)
    }

    private func finish(_ pair: PublishedCertificate, version: String, preceding: String?) async throws -> String {
        let expected = ExpectedPublication(predecessor: preceding, pair: pair)
        let serving = try await handoff(version: version, allowAbsent: preceding == nil, expected: expected)
        _ = try await reconcileCandidates(serving: serving)
        return version
    }

    private func handoff(version: String, allowAbsent: Bool, expected: ExpectedPublication? = nil) async throws -> Confirmed {
        // Read target first. If another writer installed this generation and advanced storage, its resourceVersion
        // has changed and a delayed install using this snapshot must fail.
        let before = try await snapshot()
        let history = try await store.history()
        guard history.current == version else { throw Failure.conflict }
        let identity = try await confirmed(version: version)
        try checkCurrentCandidate(history: history, version: version, pair: identity.pair)
        guard expected.map({ $0.predecessor == history.previous && $0.pair == identity.pair }) ?? true else {
            throw Failure.unconfirmed
        }
        if let before {
            if before.version == version {
                guard before.matches(identity), try await snapshot() == before else { throw Failure.conflict }
                return identity
            }
            try await checkPredecessor(before, current: identity, history: history)
        } else if !allowAbsent {
            throw Failure.conflict
        }
        let latest = try await store.history()
        guard latest.current == version, latest.previous == history.previous, identity.validity.isCurrent else { throw Failure.conflict }
        try checkCurrentCandidate(history: latest, version: version, pair: identity.pair)
        guard try await target.verifyActive(binding).matches(before) else { throw Failure.conflict }
        try await attemptWrite { try await target.install(identity, replacing: before, for: binding) }
        guard let installed = try await snapshot(), installed.matches(identity),
              before == nil || (installed.uid == before?.uid && installed.resourceVersion != before?.resourceVersion),
              try await store.history().current == version else { throw Failure.unconfirmed }
        return identity
    }

    private func checkPredecessor(_ before: ServingCertificateSnapshot, current: Confirmed, history: CertificateHistory) async throws {
        guard before.version == history.previous, let created = history.creationDates[current.version],
              try await store.read(version: before.version, stage: CertificateHistory.previousLabel) == before.pair else {
            throw Failure.conflict
        }
        // The exact previous pair was trusted when its successor was staged. Validate it at that AWS timestamp
        // while continuing to require the successor's chain and validity at the current time.
        let previous = try await before.pair.validatePredecessor(hostname: binding.site.hostname, roots: roots, successorCreated: created)
        guard current.validity.advances(previous) else { throw Failure.conflict }
    }

    private func snapshot() async throws -> ServingCertificateSnapshot? {
        let authority = try await target.verifyActive(binding)
        let state = try await target.snapshot(for: binding)
        guard authority.matches(state) else { throw Failure.conflict }
        if let state {
            guard state.binding == binding, !state.uid.isEmpty, !state.resourceVersion.isEmpty,
                  CertificateHistory.validVersion(state.version) else { throw Failure.conflict }
        }
        return state
    }

    private func checkCurrentCandidate(history: CertificateHistory, version: String, pair: PublishedCertificate) throws {
        guard history.current == version else { throw Failure.conflict }
        for candidate in history.candidates where candidate.version == version {
            guard candidate.predecessor == history.previous, requestVersion(pair, predecessor: candidate.predecessor) == version else {
                throw Failure.uncertainHistory
            }
        }
    }

    private func requestVersion(_ pair: PublishedCertificate, predecessor: String?) -> String {
        let input = [binding.site.arn, binding.site.hostname, predecessor ?? "first-use", pair.chain].joined(separator: "\n")
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}


extension CertificatePublisher {
    /// A periodic reconciliation can repeat this after an interrupted run. It reports remaining labels,
    /// including candidates of the still-current predecessor, which remain eligible for their writers.
    func reconcileCandidates(currentVersion: String) async throws -> Set<CertificateCandidate> {
        let serving = try await handoff(version: currentVersion, allowAbsent: false)
        return try await reconcileCandidates(serving: serving)
    }

    /// For candidates based on the still-current predecessor, only independently fenced abandonment permits
    /// targeted cleanup. No age-based or bulk retirement is allowed.
    func retireAbandonedCandidate(
        _ candidate: CertificateCandidate, currentVersion: String, authority: any CertificateCandidateRetirementAuthority
    ) async throws {
        let serving = try await handoff(version: currentVersion, allowAbsent: false)
        let history = try await store.history()
        guard history.current == serving.version, candidate.version != history.current, candidate.version != history.previous,
              history.versions.contains(candidate.version) else { throw Failure.conflict }
        guard history.candidate(version: candidate.version).map({ $0 == candidate }) ?? true else { throw Failure.conflict }
        try await authority.fenceAbandoned(candidate, for: binding)
        try await clear(candidate, serving: serving, allowPublished: false)
    }

    private func reconcileCandidates(serving: Confirmed) async throws -> Set<CertificateCandidate> {
        let history = try await store.history()
        guard history.current == serving.version else { throw Failure.conflict }
        for candidate in history.candidates.sorted(by: { $0.version < $1.version }) {
            if candidate.version == serving.version {
                // The custom label on the served version is redundant. AWSCURRENT is never removed.
                try checkCurrentCandidate(history: history, version: serving.version, pair: serving.pair)
                try await clear(candidate, serving: serving, allowPublished: true)
            } else if candidate.version != history.previous, candidate.predecessor != serving.version {
                // This candidate was observed before the fresh serving comparison in clear(). Its predecessor
                // must already have served before staging. If current still serves and differs from predecessor,
                // that predecessor is obsolete and can never again satisfy AWS promotion.
                try await clear(candidate, serving: serving, allowPublished: false)
            }
        }
        let remaining = try await store.history()
        guard remaining.current == serving.version else { throw Failure.conflict }
        return remaining.candidates
    }

    private func checkCandidate(_ candidate: CertificateCandidate) async throws {
        let pair = try await store.read(version: candidate.version, stage: candidate.label)
        guard requestVersion(pair, predecessor: candidate.predecessor) == candidate.version else {
            throw Failure.uncertainHistory
        }
    }

    private func clear(_ candidate: CertificateCandidate, serving: Confirmed, allowPublished: Bool) async throws {
        let latest = try await store.history()
        guard latest.current == serving.version, candidate.version != latest.previous,
              (candidate.version == latest.current) == allowPublished else { throw Failure.conflict }
        let recorded = latest.candidate(version: candidate.version)
        if let recorded {
            guard recorded == candidate else { throw Failure.conflict }
            if !allowPublished {
                try await checkCandidate(candidate)
            }
        }
        guard try await store.read(version: serving.version, stage: CertificateHistory.currentLabel) == serving.pair,
              let actual = try await snapshot(), actual.matches(serving), serving.validity.isCurrent else { throw Failure.conflict }
        if recorded != nil {
            try await attemptWrite { try await store.clearCandidate(candidate) }
        }
        let cleared = try await store.history()
        guard cleared.current == serving.version, cleared.candidate(version: candidate.version) == nil else { throw Failure.unconfirmed }
    }

    private func attemptWrite(_ write: () async throws -> Void) async throws {
        try Task.checkCancellation()
        do {
            try await write()
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A transport failure can follow a committed write. Callers require exact readback.
            try Task.checkCancellation()
        }
    }

    private func confirmed(version: String) async throws -> Confirmed {
        let pair = try await store.read(version: version, stage: CertificateHistory.currentLabel)
        let validity = try await pair.validate(hostname: binding.site.hostname, roots: roots)
        try checkCurrentCandidate(history: await store.history(), version: version, pair: pair)
        guard validity.isCurrent else { throw Failure.conflict }
        return Confirmed(binding: binding, version: version, pair: pair, validity: validity)
    }
}
