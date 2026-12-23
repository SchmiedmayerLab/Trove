// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import X509


struct CertificatePublisherTests {
    struct Fixture {
        let old: PublishedCertificate
        let new: PublishedCertificate
        let newest: PublishedCertificate
        let roots: CertificateStore

        init() throws {
            let now = Date()
            let first = try TransportCertificates(hostname: site.hostname, now: now.addingTimeInterval(-7200))
            let second = try TransportCertificates(hostname: site.hostname, now: now.addingTimeInterval(-3600))
            let third = try TransportCertificates(hostname: site.hostname, now: now)
            old = Self.pair(first)
            new = Self.pair(second)
            newest = Self.pair(third)
            roots = try CertificateStore([first, second, third].map {
                try Certificate(pemEncoded: String(decoding: $0.authority, as: UTF8.self))
            })
        }

        static func pair(_ source: TransportCertificates) -> PublishedCertificate {
            PublishedCertificate(chain: String(decoding: source.certificate, as: UTF8.self), key: String(decoding: source.privateKey, as: UTF8.self))
        }

        func publisher(_ store: Store, _ target: Target) throws -> CertificatePublisher {
            try CertificatePublisher(store: store, target: target, binding: binding, roots: roots)
        }
    }

    actor Store: CertificatePublicationStore {
        struct LostAcknowledgement: Error {}

        enum Fault {
            case none
            case lostAcknowledgements
            case interrupted
            case corruptStaged
            case corruptCurrent
        }

        let site = CertificatePublisherTests.site
        var current: String?
        var previous: String?
        var candidates: Set<CertificateCandidate> = []
        var creationDates: [String: Date] = [:]
        var cleared: Set<CertificateCandidate> = []
        var values: [String: PublishedCertificate] = [:]
        var stages = 0
        var promotions = 0
        var promotionRequests = 0
        var fault: Fault
        var beforePromotion: (@Sendable () async throws -> Void)?

        init(_ initial: PublishedCertificate? = nil, fault: Fault = .none, initialCreated: Date = Date().addingTimeInterval(-172800)) {
            self.fault = fault
            if let initial {
                current = original
                values[original] = initial
                creationDates[original] = initialCreated
            }
        }

        func history() -> CertificateHistory {
            CertificateHistory(current: current, previous: previous, candidates: candidates, creationDates: creationDates)
        }

        func read(version: String, stage: String) throws -> PublishedCertificate {
            let matches = stage == CertificateHistory.currentLabel && current == version
                || stage == CertificateHistory.previousLabel && previous == version
                || candidates.contains { $0.version == version && $0.label == stage }
            guard matches, let pair = values[version] else { throw CertificatePublisher.Failure.unconfirmed }
            let corruptCandidate = fault == .corruptStaged && candidates.contains(where: { $0.version == version })
            if corruptCandidate || fault == .corruptCurrent && version == current && previous != nil {
                return PublishedCertificate(chain: "invalid", key: "invalid")
            }
            return pair
        }

        func stage(_ pair: PublishedCertificate, candidate: CertificateCandidate) throws {
            let version = candidate.version
            if let existing = values[version] {
                guard existing == pair else { throw CertificatePublisher.Failure.conflict }
                return
            }
            if values.isEmpty {
                // AWS attaches AWSCURRENT automatically on initial PutSecretValue.
                guard candidate.predecessor == nil else { throw CertificatePublisher.Failure.conflict }
                current = version
                promotions += 1
            }
            stages += 1
            candidates.insert(candidate)
            values[version] = pair
            creationDates[version] = Date()
            if fault == .lostAcknowledgements { throw LostAcknowledgement() }
        }

        func seedStaged(_ pair: PublishedCertificate, candidate: CertificateCandidate, created: Date) {
            stages += 1
            candidates.insert(candidate)
            values[candidate.version] = pair
            creationDates[candidate.version] = created
        }

        func seedInterrupted(_ pair: PublishedCertificate, version: String, created: Date, candidate: CertificateCandidate? = nil) {
            if let candidate {
                candidates.insert(candidate)
            }
            previous = current
            current = version
            values[version] = pair
            creationDates[version] = created
        }

        func onPromotion(_ callback: @escaping @Sendable () async throws -> Void) {
            beforePromotion = callback
        }

        func promote(version: String, replacing predecessor: String) async throws {
            promotionRequests += 1
            let callback = beforePromotion
            beforePromotion = nil
            try await callback?()
            if fault == .interrupted {
                fault = .none
                throw LostAcknowledgement()
            }
            // AWS requires the old version ID when the label belongs to a different version.
            if current == version {
                return
            }
            guard current == nil || current == predecessor, values[version] != nil else { throw CertificatePublisher.Failure.conflict }
            promotions += 1
            previous = current
            current = version
            if fault == .lostAcknowledgements { throw LostAcknowledgement() }
        }

        func clearCandidate(_ candidate: CertificateCandidate) throws {
            guard candidates.remove(candidate) != nil else { throw LostAcknowledgement() }
            cleared.insert(candidate)
            if fault == .lostAcknowledgements { throw LostAcknowledgement() }
        }
    }

    actor Target: CertificateServingTarget {
        var state: ServingCertificateSnapshot?
        var installs = 0
        var lastConfirmation: CertificatePublisher.Confirmed?
        let activeBinding: CertificateServingBinding
        var authority: CertificateServingAuthority
        var beforeInstall: (@Sendable () async throws -> Void)?

        init(
            _ initial: ServingCertificateSnapshot? = nil,
            activeBinding: CertificateServingBinding = binding,
            authority: CertificateServingAuthority? = nil
        ) {
            state = initial ?? .init(binding: binding, uid: binding.servingSecretUID, resourceVersion: "empty", content: .empty)
            self.activeBinding = activeBinding
            self.authority = authority ?? initial.map { .registered(uid: $0.uid) } ?? .registered(uid: binding.servingSecretUID, permitsEmpty: true)
        }

        func verifyActive(_ binding: CertificateServingBinding) throws -> CertificateServingAuthority {
            guard binding == activeBinding else { throw CertificatePublisher.Failure.conflict }
            return authority
        }

        func snapshot(for binding: CertificateServingBinding) throws -> ServingCertificateSnapshot {
            _ = try verifyActive(binding)
            guard let state else { throw CertificatePublisher.Failure.conflict }
            return state
        }

        func onInstall(_ callback: @escaping @Sendable () async throws -> Void) {
            beforeInstall = callback
        }

        func install(
            _ confirmed: CertificatePublisher.Confirmed, replacing snapshot: ServingCertificateSnapshot, for binding: CertificateServingBinding
        ) async throws {
            let callback = beforeInstall
            beforeInstall = nil
            try await callback?()
            let authority = try verifyActive(binding)
            guard authority.matches(snapshot), confirmed.binding == binding,
                  state?.uid == snapshot.uid, state?.resourceVersion == snapshot.resourceVersion else {
                throw CertificatePublisher.Failure.conflict
            }
            installs += 1
            lastConfirmation = confirmed
            state = .init(
                binding: binding,
                uid: "object",
                resourceVersion: "installed-\(installs)",
                version: confirmed.version,
                pair: confirmed.pair
            )
            self.authority = .registered(uid: "object")
            throw Store.LostAcknowledgement()
        }
    }

    static let site = CertificatePublicationSite(
        arn: "arn:aws:secretsmanager:us-west-2:123456789012:secret:tls-certificate-AbC123",
        environment: "staging",
        hostname: "test.example.org"
    )
    static let binding = CertificateServingBinding(
        site: site,
        generation: "generation",
        clusterUID: "cluster",
        servingSecretUID: "object",
        namespace: "trove",
        secretName: "trove-main-tls-secret"
    )
    static let original = String(repeating: "a", count: 32)
    static let other = String(repeating: "b", count: 32)

    static func serving(_ pair: PublishedCertificate, version: String = original) -> ServingCertificateSnapshot {
        .init(binding: binding, uid: "object", resourceVersion: "initial", version: version, pair: pair)
    }

    @Test
    func requiresExactPairAndCurrentTrust() async throws {
        let fixture = try Fixture()
        let store = Store()
        let target = Target()
        let publisher = try fixture.publisher(store, target)
        let pair = fixture.new
        let wrong = try TransportCertificates(hostname: "wrong.example.org")
        let expired = try TransportCertificates(hostname: Self.site.hostname, expired: true)
        let future = try TransportCertificates(hostname: Self.site.hostname, now: Date().addingTimeInterval(172800))
        for source in [wrong, expired, future] {
            let authority = try Certificate(pemEncoded: String(decoding: source.authority, as: UTF8.self))
            let verifier = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: CertificateStore([authority]))
            await refused { _ = try await verifier.publish(Fixture.pair(source), authorization: .firstUse) }
        }
        let untrusted = try TransportCertificates(hostname: Self.site.hostname)
        for candidate in [
            Fixture.pair(untrusted),
            PublishedCertificate(chain: pair.chain, key: fixture.old.key),
            PublishedCertificate(chain: pair.chain + "\n" + fixture.old.chain, key: pair.key),
            PublishedCertificate(chain: pair.chain, key: pair.key + "\n" + pair.key),
            PublishedCertificate(chain: "garbage", key: pair.key)
        ] {
            await refused { _ = try await publisher.publish(candidate, authorization: .firstUse) }
        }
        let encoded = try pair.encoded()
        let identical = try PublishedCertificate.decode(encoded) == pair
        #expect(identical)
        await refused { _ = try PublishedCertificate.decode("{\"tls.key\":\"\"," + encoded.dropFirst()) }
        #expect(await store.stages == 0)
    }
}


extension CertificatePublisherTests {
    @Test
    func renewalMustAdvanceBothDates() {
        let now = Date()
        let start = now.addingTimeInterval(-120)
        let end = now.addingTimeInterval(120)
        let current = PublishedCertificate.Validity(start: start, end: end)
        let laterStart = PublishedCertificate.Validity(start: start.addingTimeInterval(10), end: end)
        let laterEnd = PublishedCertificate.Validity(start: start, end: end.addingTimeInterval(10))
        #expect(current.isCurrent)
        #expect(!laterStart.advances(current))
        #expect(!laterEnd.advances(current))
    }

    @Test
    func firstUseAndLostAcknowledgementsAreBoundToOnePair() async throws {
        let fixture = try Fixture()
        let store = Store(fault: .lostAcknowledgements)
        let target = Target()
        let publisher = try fixture.publisher(store, target)
        await refused { _ = try await publisher.publish(fixture.old, authorization: .replacing(Self.original)) }
        #expect(await store.stages == 0)
        let first = try await publisher.publish(fixture.old, authorization: .firstUse)
        let retry = try await publisher.publish(fixture.old, authorization: .firstUse)
        #expect(retry == first)
        await refused { _ = try await publisher.publish(fixture.new, authorization: .firstUse) }
        #expect(await store.stages == 1)
        #expect(await store.promotions == 1)
        #expect(await store.promotionRequests == 0)
        #expect(await target.state?.version == first)
        #expect(await target.installs == 1)
        #expect(await store.candidates.isEmpty)
    }

    @Test
    func interruptedPromotionResumesWithoutRestaging() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old, fault: .interrupted)
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)
        let request = CertificatePublisher.Authorization.replacing(Self.original)
        let unchanged = try await publisher.publish(fixture.old, authorization: request)
        #expect(unchanged == Self.original)
        await refused { _ = try await publisher.publish(fixture.new, authorization: request) }
        #expect(await store.current == Self.original)
        let pending = try #require(await store.candidates.first)
        let renewed = try await publisher.publish(fixture.new, authorization: request)
        #expect(renewed == pending.version)
        await refused { _ = try await publisher.publish(fixture.old, authorization: .replacing(renewed)) }
        #expect(await store.stages == 1)
        #expect(await store.promotions == 1)
        #expect(await target.state?.version == renewed)
    }

    @Test
    func competingCandidatesCannotMoveOneAnothersLabelsOrPromoteFromStalePredecessor() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old, fault: .lostAcknowledgements)
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)
        await store.onPromotion {
            _ = try await publisher.publish(fixture.newest, authorization: .replacing(Self.original))
        }
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        #expect(await store.stages == 2)
        #expect(await store.promotions == 1)
        #expect(await store.candidates.isEmpty)
        #expect(await store.cleared.count == 2)
        #expect(await store.values.count == 3)
        let current = try #require(await store.current)
        let serving = try #require(await target.state)
        let identical = serving.pair == fixture.newest
        #expect(identical)
        #expect(serving.version == current)
    }

    @Test
    func stalledHandoffCannotRollBackAfterNextPromotion() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old, fault: .lostAcknowledgements)
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)
        await target.onInstall {
            let version = try #require(await store.current)
            // B is durable but its serving write has not started. C must first finish B's handoff.
            #expect(await target.state?.version == Self.original)
            _ = try await publisher.publish(fixture.newest, authorization: .replacing(version))
        }
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        let current = try #require(await store.current)
        let serving = try #require(await target.state)
        let identical = serving.pair == fixture.newest
        #expect(identical)
        #expect(serving.version == current)
        #expect(await store.promotions == 2)
        #expect(await target.installs == 2)
    }

    @Test
    func failedHandoffBlocksLaterPromotionUntilReconciled() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old)
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)
        await target.onInstall { throw CertificatePublisher.Failure.conflict }
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        let second = try #require(await store.current)
        #expect(second != Self.original)
        #expect(await target.state?.version == Self.original)
        await target.onInstall { throw CertificatePublisher.Failure.conflict }
        await refused { _ = try await publisher.publish(fixture.newest, authorization: .replacing(second)) }
        #expect(await store.stages == 1)
        #expect(await store.promotions == 1)
        #expect(await target.state?.version == Self.original)
        await store.onPromotion {
            #expect(await target.state?.version == second)
        }
        let third = try await publisher.publish(fixture.newest, authorization: .replacing(second))
        #expect(await target.state?.version == third)
        #expect(await target.installs == 2)
        #expect(await store.promotions == 2)
    }

    @Test
    func unknownGenerationAndMissingOrIncorrectServingPredecessorBlockPromotion() async throws {
        let fixture = try Fixture()
        let otherBinding = CertificateServingBinding(
            site: Self.site,
            generation: "other",
            clusterUID: "other",
            servingSecretUID: "object",
            namespace: "trove",
            secretName: "trove-main-tls-secret"
        )
        for target in [
            Target(), Target(Self.serving(fixture.old), activeBinding: otherBinding),
            Target(Self.serving(fixture.new)), Target(Self.serving(fixture.old, version: Self.other)),
            Target(Self.serving(fixture.old), authority: .registered(uid: "different-object")),
            Target(authority: .registered(uid: "missing-object"))
        ] {
            let store = Store(fixture.old)
            let publisher = try fixture.publisher(store, target)
            await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
            #expect(await store.stages == 0)
            #expect(await store.promotions == 0)
        }
        let store = Store(fixture.old)
        let target = Target()
        let publisher = try fixture.publisher(store, target)
        await refused { _ = try await publisher.restore(version: Self.other) }
        _ = try await publisher.restore(version: Self.original)
        #expect(await target.state?.version == Self.original)
    }

    @Test
    func conflictingReadbackNeverReachesServingTarget() async throws {
        let fixture = try Fixture()
        for fault in [Store.Fault.corruptStaged, .corruptCurrent] {
            let store = Store(fixture.old, fault: fault)
            let target = Target(Self.serving(fixture.old))
            let publisher = try fixture.publisher(store, target)
            await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
            #expect(await target.installs == 0)
            #expect(await target.state?.version == Self.original)
        }
    }

    func refused(_ attempt: () async throws -> Void) async {
        do {
            try await attempt()
            Issue.record("Expected certificate operation to fail")
        } catch is CertificatePublisher.Failure {
            return
        } catch {
            Issue.record("Unexpected error type")
        }
    }
}
