// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SotoSecretsManager
import Testing
@testable import TroveServer


struct CertificatePublisherSettlingTests {
    private typealias Fixture = CertificatePublisherTests.Fixture
    private typealias Failure = CertificatePublisher.Failure

    /// One publisher process: its own connection to the store and its own budget.
    private static func withStore(
        _ secrets: EventualSecrets, clock: ManualClock, body: (AWSCertificateStore) async throws -> Void
    ) async throws {
        let site = CertificatePublisherTests.site
        let identity = try AWSCertificateStore.Identity(arn: site.arn, environment: [
            "TROVE_ENVIRONMENT": site.environment, "TROVE_TLS_HOSTNAME": site.hostname, "AWS_REGION": "us-west-2",
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-staging-certpub-0123456789abcdef0123456789abcdef",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/projected/token"
        ])
        let client = AWSClient(
            credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key"),
            retryPolicy: .noRetry,
            httpClient: secrets
        )
        do {
            let service = SecretsManager(client: client, region: identity.secret.region)
            try await body(await AWSCertificateStore.connect(
                identity: identity, service: service, generation: "generation", settling: clock.budget()
            ))
        } catch {
            try? await client.shutdown()
            throw error
        }
        try await client.shutdown()
    }

    private static func publisher(
        _ fixture: Fixture, store: AWSCertificateStore, target: CertificatePublisherTests.Target
    ) throws -> CertificatePublisher {
        try CertificatePublisher(store: store, target: target, binding: CertificatePublisherTests.binding, roots: fixture.roots)
    }

    private static func renew(_ fixture: Fixture, store: AWSCertificateStore, target: CertificatePublisherTests.Target) async throws -> String {
        try await publisher(fixture, store: store, target: target)
            .publish(fixture.new, authorization: .replacing(CertificatePublisherTests.original))
    }

    @Test
    func onlyADisagreementIsUnsettled() throws {
        let first = CertificatePublisherTests.original
        let second = CertificatePublisherTests.other
        let current = CertificateHistory.currentLabel
        let now = Date()
        let listed: [SecretsManager.SecretVersionsListEntry] = [.init(createdDate: now, versionId: first, versionStages: [current])]
        let differing: [[String: [String]]] = [[:], [second: [current]], [first: [current], second: [CertificateHistory.previousLabel]]]
        for described in differing {
            #expect(throws: Failure.unsettledHistory) { try CertificateHistory(versions: listed, described: described) }
        }
        #expect(throws: Failure.unsettledHistory) { try CertificateHistory(versions: [], described: [first: [current]]) }
        // Both reads agree in these cases, so waiting cannot help.
        #expect(throws: Failure.uncertainHistory) {
            try CertificateHistory(versions: [.init(createdDate: now, versionId: first)], described: [:])
        }
        #expect(throws: Failure.uncertainHistory) {
            try CertificateHistory(versions: [.init(versionId: first, versionStages: [current])], described: [first: [current]])
        }
        #expect(throws: Failure.uncertainHistory) {
            let conflicting = listed + [.init(createdDate: now, versionId: second, versionStages: [current])]
            return try CertificateHistory(versions: conflicting, described: [first: [current], second: [current]])
        }
        #expect(CertificatePublisherCommand.failureMessage(Failure.unsettledHistory) == "Certificate publication failed: unsettledHistory.")
    }
}


extension CertificatePublisherSettlingTests {
    @Test(arguments: Write.allCases, [Lag(description: .seconds(130)), Lag(listing: .seconds(130))])
    func renewalWaitsUntilTheReadsAgree(write: Write, lag: Lag) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(try await store.history().current == version)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.requests == [.stage, .promote, .clear])
        #expect(await target.installs == 1)
        #expect(clock.elapsed == .seconds(130))
        #expect(await secrets.waits == Waits(disagreeing: 26))
    }

    /// Both reads agree on the state before the write, so only the write itself shows that they are out of date.
    @Test(arguments: [Write.stage, .promote, .clear], [Outcome.acknowledged] + Outcome.applied)
    func agreeingReadsWithoutTheEffectOfAWriteAreNotUsed(write: Write, outcome: Outcome) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(
            fixture.old,
            clock: clock,
            lags: [write: Lag(description: .seconds(60), listing: .seconds(60))],
            outcomes: [write: outcome]
        )
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.requests == [.stage, .promote, .clear])
        #expect(clock.elapsed == .seconds(60))
        #expect(await secrets.waits == Waits(agreeingButStale: 12))
    }

    @Test(arguments: [Write.stage, .promote])
    func valueThatTheHistoryAlreadyNamesIsReadAgain(write: Write) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: Lag(value: .seconds(60))])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.requests == [.stage, .promote, .clear])
        #expect(clock.elapsed == .seconds(60))
        #expect(await secrets.waits == Waits(missingValue: 12))
    }

    /// The first-use Job runs once, so a lost answer must not end it while the store still looks empty.
    @Test(arguments: [Outcome.acknowledged] + Outcome.applied)
    func firstUseWaitsForItsOnlyWrite(outcome: Outcome) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(
            nil, clock: clock, lags: [.stage: Lag(description: .seconds(130), listing: .seconds(130))], outcomes: [.stage: outcome]
        )
        let target = CertificatePublisherTests.Target()
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.publisher(fixture, store: store, target: target).publish(fixture.new, authorization: .firstUse)
            #expect(await target.state?.version == version)
        }
        #expect(await secrets.requests == [.stage, .clear])
        #expect(await target.installs == 1)
        #expect(clock.elapsed == .seconds(130))
        #expect(await secrets.waits == Waits(agreeingButStale: 26))
    }
}


extension CertificatePublisherSettlingTests {
    @Test(arguments: [Write.earlier, .stage, .promote], [Lag(description: Lag.permanent), Lag(listing: Lag.permanent)])
    func permanentDisagreementEndsWithTheBudget(write: Write, lag: Lag) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [write: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        let expected: [Write] = write == .earlier ? [] : write == .stage ? [.stage] : [.stage, .promote]
        #expect(await secrets.requests == expected)
        #expect(await target.installs == 0)
        #expect(await target.state?.version == CertificatePublisherTests.original)
        #expect(clock.elapsed == CertificateSettlingBudget.limit)
        #expect(await secrets.waits == Waits(disagreeing: 121))
    }

    /// The effect never appears: AWS did not receive the request, or its reads stay out of date.
    @Test(arguments: [Write.stage, .promote], [Outcome.acknowledged] + Outcome.unanswered)
    func missingEffectEndsWithTheBudget(write: Write, outcome: Outcome) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(
            fixture.old,
            clock: clock,
            lags: [write: Lag(description: Lag.permanent, listing: Lag.permanent)],
            outcomes: [write: outcome]
        )
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        let expected: [Write] = write == .stage ? [.stage] : [.stage, .promote]
        #expect(await secrets.requests == expected)
        #expect(await target.installs == 0)
        #expect(clock.elapsed == CertificateSettlingBudget.limit)
        #expect(await secrets.waits == Waits(agreeingButStale: outcome == .dropped ? 0 : 121))
    }

    @Test(arguments: [Write.stage, .promote])
    func refusedWriteFailsAtOnce(write: Write) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, outcomes: [write: .refused])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: write == .stage ? Failure.unconfirmed : .conflict) {
                _ = try await Self.renew(fixture, store: store, target: target)
            }
        }
        let expected: [Write] = write == .stage ? [.stage] : [.stage, .promote]
        #expect(await secrets.requests == expected)
        #expect(await target.installs == 0)
        #expect(clock.elapsed == .zero)
    }

    @Test
    func allWaitsOfAProcessShareOneBudget() async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let lag = Lag(description: .seconds(250))
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [.stage: lag, .promote: lag, .clear: lag])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        #expect(await secrets.requests == [.stage, .promote, .clear])
        #expect(clock.elapsed == CertificateSettlingBudget.limit)
    }

    /// The next process does not know the write. When its reads agree on the state before it, it sends the identical request again.
    @Test(arguments: [Duration.zero, .seconds(700)])
    func theNextProcessCompletesTheRenewal(listing: Duration) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(fixture.old, clock: clock, lags: [.stage: Lag(description: .seconds(700), listing: listing)])
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.unsettledHistory) { _ = try await Self.renew(fixture, store: store, target: target) }
        }
        #expect(await secrets.requests == [.stage])
        let versions = await secrets.versions
        try await Self.withStore(secrets, clock: clock) { store in
            let version = try await Self.renew(fixture, store: store, target: target)
            #expect(await target.state?.version == version)
        }
        let expected: [Write] = listing == .zero ? [.stage, .promote, .clear] : [.stage, .stage, .promote, .clear]
        #expect(await secrets.requests == expected)
        #expect(await Set(secrets.versions.keys) == Set(versions.keys))
        #expect(clock.elapsed == .seconds(700))
    }

    @Test(arguments: [Outcome.acknowledged] + Outcome.unanswered)
    func registrationRevokedWhileWaitingStopsTheProcess(outcome: Outcome) async throws {
        let fixture = try Fixture()
        let clock = ManualClock()
        let secrets = try EventualSecrets(
            fixture.old,
            clock: clock,
            lags: [.stage: Lag(description: Lag.permanent)],
            outcomes: [.stage: outcome],
            revocation: .seconds(60)
        )
        let target = CertificatePublisherTests.Target(CertificatePublisherTests.serving(fixture.old))
        try await Self.withStore(secrets, clock: clock) { store in
            await #expect(throws: Failure.conflict) { _ = try await Self.renew(fixture, store: store, target: target) }
            await #expect(throws: Failure.conflict) { _ = try await store.history() }
        }
        #expect(await secrets.requests == [.stage])
        #expect(await target.installs == 0)
        #expect(clock.elapsed == .seconds(60))
    }
}
