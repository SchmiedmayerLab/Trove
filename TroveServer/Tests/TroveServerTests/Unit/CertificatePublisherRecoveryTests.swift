// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import Testing
@testable import TroveServer
import X509


extension CertificatePublisherTests {
    private struct RetirementAuthority: CertificateCandidateRetirementAuthority {
        let allowed: CertificateCandidate?

        func fenceAbandoned(_ candidate: CertificateCandidate, for binding: CertificateServingBinding) throws {
            guard allowed == candidate, binding == CertificatePublisherTests.binding else {
                throw CertificatePublisher.Failure.conflict
            }
        }
    }

    private static func candidate(_ pair: PublishedCertificate, predecessor: String?) -> CertificateCandidate {
        let input = [site.arn, site.hostname, predecessor ?? "first-use", pair.chain].joined(separator: "\n")
        let version = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(version: version, predecessor: predecessor)
    }

    @Test
    func expiredPredecessorAllowsOnlyExactPreviouslyStagedSuccessor() async throws {
        let now = Date()
        let prior = try TransportCertificates(hostname: Self.site.hostname, now: now.addingTimeInterval(-90_000))
        let next = try TransportCertificates(hostname: Self.site.hostname, now: now)
        let old = Fixture.pair(prior)
        let new = Fixture.pair(next)
        let roots = try CertificateStore([prior, next].map {
            try Certificate(pemEncoded: String(decoding: $0.authority, as: UTF8.self))
        })
        let authorization = CertificatePublisher.Authorization.replacing(Self.original)
        let store = Store(old, fault: .lostAcknowledgements)
        let target = Target(Self.serving(old))
        let publisher = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: roots)
        await refused { _ = try await publisher.publish(new, authorization: authorization) }
        #expect(await store.stages == 0)

        // The initial attempt staged this exact successor while A was valid, then stopped before promotion.
        let candidate = Self.candidate(new, predecessor: Self.original)
        await store.seedStaged(new, candidate: candidate, created: now.addingTimeInterval(-7200))
        let version = try await publisher.publish(new, authorization: authorization)
        #expect(version == candidate.version)
        #expect(await store.stages == 1)
        #expect(await store.promotions == 1)
        #expect(await target.state?.version == version)
        #expect(await target.installs == 1)
    }

    @Test
    func expiredPredecessorRejectsLateOrMismatchedStaging() async throws {
        let now = Date()
        let prior = try TransportCertificates(hostname: Self.site.hostname, now: now.addingTimeInterval(-90_000))
        let next = try TransportCertificates(hostname: Self.site.hostname, now: now)
        let old = Fixture.pair(prior)
        let new = Fixture.pair(next)
        let mismatched = PublishedCertificate(chain: new.chain, key: old.key)
        let roots = try CertificateStore([prior, next].map {
            try Certificate(pemEncoded: String(decoding: $0.authority, as: UTF8.self))
        })
        let candidate = Self.candidate(new, predecessor: Self.original)
        for pair in [new, mismatched] {
            let store = Store(old)
            let created = pair == new ? now : now.addingTimeInterval(-7200)
            await store.seedStaged(pair, candidate: candidate, created: created)
            let target = Target(Self.serving(old))
            let publisher = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: roots)
            await refused { _ = try await publisher.publish(new, authorization: .replacing(Self.original)) }
            #expect(await store.promotions == 0)
            #expect(await store.stages == 1)
            #expect(await target.installs == 0)
        }
    }

    @Test
    func stagedCandidateCannotPredateItsPredecessorCreation() async throws {
        let fixture = try Fixture()
        let now = Date()
        let candidate = Self.candidate(fixture.new, predecessor: Self.original)
        let store = Store(fixture.old, initialCreated: now.addingTimeInterval(-1800))
        await store.seedStaged(fixture.new, candidate: candidate, created: now.addingTimeInterval(-3600))
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)

        // Both certificates and the staged pair are otherwise valid. The AWS creation chronology is contradictory.
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        #expect(await store.promotionRequests == 0)
        #expect(await store.promotions == 0)
        #expect(await store.current == Self.original)
        #expect(await store.previous == nil)
        #expect(await store.candidates == [candidate])
        #expect(await target.installs == 0)
        #expect(await target.state?.version == Self.original)
    }

    @Test
    func contradictoryCurrentCandidateLabelsPreventAnyServingInstall() async throws {
        let fixture = try Fixture()
        let actual = Self.candidate(fixture.new, predecessor: Self.original)
        let contradictory = [
            CertificateCandidate(version: actual.version, predecessor: Self.other),
            CertificateCandidate(version: Self.other, predecessor: Self.original)
        ]
        for candidate in contradictory {
            let store = Store(fixture.old)
            await store.seedInterrupted(fixture.new, version: candidate.version, created: Date(), candidate: candidate)
            for target in [Target(Self.serving(fixture.old)), Target()] {
                let publisher = try fixture.publisher(store, target)
                await refused { _ = try await publisher.restore(version: candidate.version) }
                #expect(await target.installs == 0)
                #expect(await store.cleared.isEmpty)
            }
        }
    }

    @Test
    func interruptedHandoffRecoversEvenAfterPredecessorExpires() async throws {
        let now = Date()
        let previous = try TransportCertificates(hostname: Self.site.hostname, now: now.addingTimeInterval(-90_000))
        let successor = try TransportCertificates(hostname: Self.site.hostname, now: now)
        let old = Fixture.pair(previous)
        let new = Fixture.pair(successor)
        let roots = try CertificateStore([previous, successor].map {
            try Certificate(pemEncoded: String(decoding: $0.authority, as: UTF8.self))
        })
        await refused { _ = try await old.validate(hostname: Self.site.hostname, roots: roots) }
        let store = Store(old)
        await store.seedInterrupted(new, version: Self.other, created: now.addingTimeInterval(-7200))
        let mismatch = Target(Self.serving(new))
        let mismatchedPublisher = try CertificatePublisher(store: store, target: mismatch, binding: Self.binding, roots: roots)
        await refused { _ = try await mismatchedPublisher.restore(version: Self.other) }
        #expect(await mismatch.installs == 0)
        let target = Target(Self.serving(old))
        let publisher = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: roots)
        _ = try await publisher.restore(version: Self.other)
        #expect(await target.state?.version == Self.other)
        let matches = await target.state?.pair == new
        #expect(matches)
        #expect(await store.promotions == 0)
    }

    @Test
    func expiredOrUntrustedHandoffCannotInstall() async throws {
        let now = Date()
        let previous = try TransportCertificates(hostname: Self.site.hostname, now: now.addingTimeInterval(-90_000))
        let successor = try TransportCertificates(hostname: Self.site.hostname)
        let expiredSuccessor = try TransportCertificates(hostname: Self.site.hostname, now: now.addingTimeInterval(-88_000))
        let wrongHost = try TransportCertificates(hostname: "wrong.example.org", now: now.addingTimeInterval(-90_000))
        let old = Fixture.pair(previous)
        let new = Fixture.pair(successor)
        let roots = try CertificateStore([previous, successor, expiredSuccessor, wrongHost].map {
            try Certificate(pemEncoded: String(decoding: $0.authority, as: UTF8.self))
        })
        // Each case has an exact recorded pair, but may be expired now, historically invalid, or for another host.
        for pair in [Fixture.pair(expiredSuccessor), new] {
            let store = Store(old)
            let created = pair == new ? now : now.addingTimeInterval(-7200)
            await store.seedInterrupted(pair, version: Self.other, created: created)
            let target = Target(Self.serving(old))
            let publisher = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: roots)
            await refused { _ = try await publisher.restore(version: Self.other) }
            #expect(await target.installs == 0)
        }
        for prior in [Fixture.pair(wrongHost), PublishedCertificate(chain: old.chain, key: new.key)] {
            let store = Store(prior)
            await store.seedInterrupted(new, version: Self.other, created: now.addingTimeInterval(-7200))
            let target = Target(Self.serving(prior))
            let publisher = try CertificatePublisher(store: store, target: target, binding: Self.binding, roots: roots)
            await refused { _ = try await publisher.restore(version: Self.other) }
            #expect(await target.installs == 0)
        }
    }

    @Test
    func activeCandidatesRequireIndependentFencingForAbandonment() async throws {
        let fixture = try Fixture()
        let store = Store(fixture.old, fault: .interrupted)
        let target = Target(Self.serving(fixture.old))
        let publisher = try fixture.publisher(store, target)
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        let pending = try #require(await store.candidates.first)
        await store.onPromotion { throw Store.LostAcknowledgement() }
        await refused { _ = try await publisher.publish(fixture.newest, authorization: .replacing(Self.original)) }
        let competing = try #require(await store.candidates.first { $0 != pending })
        let remaining = try await publisher.reconcileCandidates(currentVersion: Self.original)
        #expect(remaining == [pending, competing])
        #expect(await store.cleared.isEmpty)

        await refused {
            try await publisher.retireAbandonedCandidate(pending, currentVersion: Self.original, authority: RetirementAuthority(allowed: nil))
        }
        #expect(await store.candidates == [pending, competing])
        let protected = CertificateCandidate(version: Self.original, predecessor: nil)
        await refused {
            try await publisher.retireAbandonedCandidate(
                protected, currentVersion: Self.original, authority: RetirementAuthority(allowed: protected)
            )
        }

        let authority = RetirementAuthority(allowed: pending)
        try await publisher.retireAbandonedCandidate(pending, currentVersion: Self.original, authority: authority)
        try await publisher.retireAbandonedCandidate(pending, currentVersion: Self.original, authority: authority)
        await refused {
            try await publisher.retireAbandonedCandidate(pending, currentVersion: Self.original, authority: RetirementAuthority(allowed: nil))
        }
        #expect(await store.candidates == [competing])
        #expect(await store.cleared == [pending])
        #expect(await store.current == Self.original)
        #expect(await store.values.count == 3)

        // An immutable retired version cannot be restaged, even by a delayed retry with the same pair.
        await refused { _ = try await publisher.publish(fixture.new, authorization: .replacing(Self.original)) }
        #expect(await store.promotions == 0)
        let winner = try await publisher.publish(fixture.newest, authorization: .replacing(Self.original))
        #expect(await target.state?.version == winner)
        #expect(await store.candidates.isEmpty)
        await refused {
            try await publisher.retireAbandonedCandidate(protected, currentVersion: winner, authority: RetirementAuthority(allowed: protected))
        }
        #expect(await store.previous == Self.original)
    }
}
