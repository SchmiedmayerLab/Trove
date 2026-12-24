//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient
import TroveSensorKit


@MainActor
private final class BoundInstallationPass {
    actor Transport: ClientTransport {
        typealias Binding = Components.Schemas.ParticipantSourceRegistration
        typealias Kind = Components.Schemas.NativeSourceRepository

        var requests: [Kind] = []
        private let bindings: [Binding]
        private let failingKind: Kind?
        private let beforeReply: (@Sendable () async -> Void)?
        private var revokedKind: Kind?

        init(bindings: [Binding], failingKind: Kind? = nil, beforeReply: (@Sendable () async -> Void)? = nil) {
            self.bindings = bindings
            self.failingKind = failingKind
            self.beforeReply = beforeReply
        }

        func revoke(_ kind: Kind) {
            revokedKind = kind
        }

        func send(
            _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
        ) async throws -> (HTTPResponse, HTTPBody?) {
            try #require(operationID == "getParticipantSourceInstallation" && request.method == .get && body == nil)
            var binding = try #require(bindings.first { request.path?.hasSuffix("/" + $0.installation.registrationID) == true })
            let kind = binding.source.repositoryKind
            requests.append(kind)
            await beforeReply?()
            if kind == failingKind {
                return (.init(status: .serviceUnavailable), nil)
            }
            if kind == revokedKind { binding.installation.revokedAt = binding.installation.createdAt.addingTimeInterval(1) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(binding)))
        }
    }

    enum Failure: Error { case reader }

    var stopped: [SensorKitCollectionSource] = []
    let journal: EventDeliveryJournal
    private let client: Client

    init(journal: EventDeliveryJournal, transport: Transport) throws {
        self.journal = journal
        client = Client(serverURL: try #require(URL(string: journal.scope.backend)), configuration: .trove, transport: transport)
    }

    func run(
        _ action: HealthDataModel.Action,
        checkSession: @escaping @MainActor @Sendable () throws -> Void = { try CollectionRefreshDeadline.check() }
    ) async throws {
        let recording = SensorDataConfiguration.Recording(configured: { [.onWrist, .pedometer] }, stop: { sensor, check in
            try check()
            self.stopped.append(sensor)
            if sensor == .onWrist { throw Failure.reader }
        })
        _ = try await HealthDataSession.runCollectionAdapters(
            action,
            journal: journal,
            recording: recording,
            authority: .init(scope: journal.scope, checkSession: checkSession, discover: { true }, makeClient: { self.client }),
            adapters: { _ in
                Issue.record("The reader error must block acquisition and normal adapters")
                return []
            }
        )
    }
}


extension CollectionRefreshRuntimeTests {
    enum RestrictiveAction: Sendable {
        case sync, refreshPlans

        var action: HealthDataModel.Action { self == .sync ? .sync : .refreshPlans }
    }

    enum Interruption: Sendable { case cancellation, sessionSwitch, budgetExpiry }

    @Test(arguments: [RestrictiveAction.sync, .refreshPlans], [false, true])
    func recurringReaderErrorStillPersistsEitherInstallationRevocation(mode: RestrictiveAction, revokeHealthKit: Bool) async throws {
        let owner = try Fixture.snapshot()
        let allowed = try sensorPlan(for: ["SRSensor.pedometerData"])
        let withdrawn = try sensorPlan(for: ["SRSensor.onWristState"])
        let kind: Components.Schemas.NativeSourceRepository = revokeHealthKit ? .healthkit : .sensorkit
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain(revokeHealthKit ? [allowed, withdrawn] : [allowed], in: journal)
            if revokeHealthKit { try await journal.stopCollection(for: #require(UUID(uuidString: withdrawn.enrollmentId))) }
            try await bindInstallations(in: journal)
        }) { scope, url in
            try await assertRevocationOnSecondPass(mode.action, kind: kind, scope: scope, url: url)
        }
    }

    private func assertRevocationOnSecondPass(
        _ action: HealthDataModel.Action, kind: Components.Schemas.NativeSourceRepository, scope: EventDeliveryJournal.Scope, url: URL
    ) async throws {
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let setups = try await journal.sourceSetups()
        let failingKind: Components.Schemas.NativeSourceRepository = kind == .healthkit ? .sensorkit : .healthkit
        let transport = BoundInstallationPass.Transport(bindings: setups.compactMap(\.binding), failingKind: failingKind)
        let pass = try BoundInstallationPass(journal: journal, transport: transport)
        await #expect(throws: BoundInstallationPass.Failure.reader) { try await pass.run(action) }
        #expect(pass.stopped == [.onWrist])
        #expect(try await journal.sourceSetups() == setups)

        await transport.revoke(kind)
        await #expect(throws: BoundInstallationPass.Failure.reader) { try await pass.run(action) }
        let expectedStops: [SensorKitCollectionSource] = kind == .sensorkit ? [.onWrist, .onWrist, .pedometer] : [.onWrist, .onWrist]
        #expect(pass.stopped == expectedStops)
        #expect(await transport.requests == [.sensorkit, .healthkit, .sensorkit, .healthkit])
        await journal.close()

        let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let retained = try await reopened.sourceSetups()
        await reopened.close()
        #expect(retained.count == setups.count)
        let revoked = try #require(retained.first { $0.binding?.source.repositoryKind == kind })
        #expect(revoked.isRevoked && revoked.binding?.installation.revokedAt != nil && revoked.binding?.source.revokedAt == nil)
        let unaffected = setups.filter { $0.binding?.source.repositoryKind != kind }
        #expect(retained.filter { $0.binding?.source.repositoryKind != kind } == unaffected)
    }

    @Test(arguments: [Interruption.cancellation, .sessionSwitch, .budgetExpiry])
    func terminalReaderRecoveryDiscardsTheInFlightReplyAndSkipsTheNextInstall(interruption: Interruption) async throws {
        let fixture = try Fixture()
        let owner = try #require(fixture.session)
        let replacement = try Fixture.snapshot()
        let allowed = try sensorPlan(for: ["SRSensor.pedometerData"])
        try await withPreparedJournal(for: owner, prepare: { journal in
            try await retain([allowed], in: journal)
            try await bindInstallations(in: journal)
        }) { scope, url in
            try await assertInterruptedRefresh(interruption, fixture: fixture, replacement: replacement, scope: scope, url: url)
        }
    }

    private func assertInterruptedRefresh(
        _ interruption: Interruption, fixture: Fixture, replacement: KeycloakSessionSnapshot, scope: EventDeliveryJournal.Scope, url: URL
    ) async throws {
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let owner = try #require(fixture.session)
        let setups = try await journal.sourceSetups()
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        let transport = BoundInstallationPass.Transport(bindings: setups.compactMap(\.binding), beforeReply: {
            switch interruption {
            case .cancellation: withUnsafeCurrentTask { $0?.cancel() }
            case .sessionSwitch: await MainActor.run { fixture.session = replacement }
            case .budgetExpiry: try? await Task.sleep(until: deadline, tolerance: .zero)
            }
        })
        await transport.revoke(.sensorkit)
        let pass = try BoundInstallationPass(journal: journal, transport: transport)
        let run = Task {
            try await CollectionRefreshDeadline.$instant.withValue(interruption == .budgetExpiry ? deadline : nil) {
                try await pass.run(.refreshPlans) {
                    try CollectionRefreshDeadline.check()
                    guard fixture.session == owner else { throw CancellationError() }
                }
            }
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(await transport.requests == [.sensorkit])
        #expect(pass.stopped == [.onWrist])
        #expect(try await journal.sourceSetups() == setups)
        await journal.close()
    }

    private func bindInstallations(in journal: EventDeliveryJournal) async throws {
        try await bindInstall(.sensorkit, in: journal)
        try await bindInstall(.healthkit, in: journal)
        // An unbound setup must not be registered during restriction-only work.
        _ = try await journal.createSource(localID: UUID(), queryDefinition: Data([0]))
    }

    private func bindInstall(_ kind: Components.Schemas.NativeSourceRepository, in journal: EventDeliveryJournal) async throws {
        let id = UUID()
        let localID = id.uuidString.lowercased()
        let sourceID = UUID().uuidString.lowercased()
        let root = journal.scope.backend + "/sources/" + sourceID
        let created = Date(timeIntervalSince1970: 1_000)
        let definition = try kind == .sensorkit
            ? SensorKitSourceDefinition().encoded()
            : HealthKitQueryDefinition(profile: .heartRate, kind: .live, start: created).encoded()
        let setup = try await journal.createSource(localID: id, queryDefinition: definition)
        try await journal.confirmSource(
            .init(
                source: .init(
                    id: sourceID,
                    keyID: localID,
                    keyEpoch: "1",
                    repositoryKind: kind,
                    repositoryScope: .init(system: root + "/repository", value: kind.rawValue),
                    kind: .participantApp,
                    eventIdentifierSystem: root + "/NamingSystem/grove-record-version-v0/" + localID + "/1",
                    identifierRoot: root,
                    participantIdentifier: .init(system: journal.scope.issuer + "/trove/participants", value: UUID().uuidString.lowercased()),
                    createdAt: created
                ),
                installation: .init(registrationID: localID, sourceID: sourceID, createdAt: created)
            ),
            for: setup,
            identityKey: Data(repeating: 1, count: 32)
        )
    }
}
