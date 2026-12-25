//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// Faults of the deployment or the provider reach every link of a registration, and links survive them.
struct ProviderSharedFaultTests {
    /// Links of different participants to one registration. Their tokens expire at once, so each use refreshes them.
    private struct Links {
        let authorization: ProviderFixture.Authorization
        let connections: ProviderConnectionService
        let registrationID: UUID
        let participants: [AuthContext]
        let ids: [UUID]
        let service: ProviderCredentialService

        init(count: Int, on app: Application) async throws {
            let authorization = ProviderFixture.Authorization()
            await authorization.setCredentialLifetime(60)
            let connections = try ProviderFixture.service(on: app, authorization: authorization)
            let registration = try ProviderFixture.registration()
            try await ProviderRegistrationStore(database: app.db).configure(
                registration, approved: true, audit: ClinicalEventStoreTests.researcher.auditContext
            )
            var participants: [AuthContext] = []
            var ids: [UUID] = []
            for index in 0..<count {
                let subject = "synthetic-participant-\(index)"
                try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
                let participant = AuthContext(
                    issuer: TestApp.issuer,
                    subject: subject,
                    email: "\(subject)@example.com",
                    roles: [TestApp.participantRole],
                    groups: [],
                    researcherRole: TestApp.researcherRole,
                    participantRole: TestApp.participantRole
                )
                await authorization.setAccount("account-\(index)")
                ids.append(try await Self.link(registration.id, participant: participant, service: connections).id)
                participants.append(participant)
            }
            self.authorization = authorization
            self.connections = connections
            registrationID = registration.id
            self.participants = participants
            self.ids = ids
            service = .init(database: app.db, vault: connections.vault, authorization: authorization)
        }

        static func link(
            _ registrationID: UUID, participant: AuthContext, service: ProviderConnectionService
        ) async throws -> ProviderConnectionService.Status {
            try await AuthContext.$current.withValue(participant) {
                let intent = try await service.start(registrationID: registrationID, redirectID: "native")
                return try await service.complete(id: intent.id, state: ProviderFixture.state(intent), code: "synthetic-code")
            }
        }

        /// Returns whether the provider refreshed the link.
        func refresh(_ index: Int) async throws -> Bool {
            do {
                try await service.renew(
                    ids[index], worker: .init(issuer: "https://example.test/workers", clientID: "worker", applicationRevision: nil), now: Date()
                )
                return true
            } catch is ProviderFailure {
                return false
            }
        }

        func connection(_ index: Int) async throws -> ProviderConnection {
            try await ProviderSQL.connection(ids[index], on: service.database)
        }

        /// Moves the last success and then the first refusal of every link more than three days into the past.
        func ageRefusals() async throws {
            let past = Date().addingTimeInterval(-ProviderCredentialService.maximumRefusalDuration - 3600)
            let sql = try ProviderSQL.sql(service.database)
            try await sql.raw("UPDATE provider_connections SET refresh_refused_since = \(bind: past)").run()
            try await sql.raw("UPDATE provider_registrations SET last_refresh = \(bind: past.addingTimeInterval(-60))").run()
        }
    }

    /// A wrong client secret is answered like a refused token, and HTTP 403 like an unknown answer.
    @Test(arguments: [ProviderFailure.reauthorizationRequired, .unavailable])
    func aFaultOfTheRegistrationEndsNoLink(answer: ProviderFailure) async throws {
        try await TestApp.withApp { app, _ in
            let links = try await Links(count: 3, on: app)
            #expect(try await links.refresh(0))
            await links.authorization.setRefreshFailure(answer)
            for _ in 0..<2 {
                for index in 0..<3 { #expect(try await !links.refresh(index)) }
            }
            try await links.ageRefusals()
            for index in 0..<3 {
                #expect(try await !links.refresh(index))
                let kept = try await links.connection(index)
                #expect(kept.status == .active && kept.refreshState == .ready && kept.credentialEnvelope != nil)
                #expect(kept.requiresReauthorization(at: Date()))
            }

            await links.authorization.setRefreshFailure(nil)
            for index in 0..<3 {
                #expect(try await links.refresh(index))
                let recovered = try await links.connection(index)
                #expect(recovered.status == .active && !recovered.requiresReauthorization(at: Date()))
            }
        }
    }

    @Test
    func oneRefusedTokenAmongHealthyLinksEndsItsLink() async throws {
        try await TestApp.withApp { app, _ in
            let links = try await Links(count: 3, on: app)
            await links.authorization.setRefusedAccounts(["account-1"])
            #expect(try await links.refresh(0))
            #expect(try await !links.refresh(1))
            #expect(try await links.connection(1).status == .active)

            // The fault can be repaired while the refresh waits for its answer, so that success does not count yet.
            let database = app.db
            await links.authorization.setDuringRefresh { try await ProviderFixture.refreshAnotherLink(on: database) }
            #expect(try await !links.refresh(1))
            #expect(try await links.connection(1).status == .active)

            await links.authorization.setDuringRefresh {}
            #expect(try await links.refresh(2))
            #expect(try await !links.refresh(1))
            let ended = try await links.connection(1)
            #expect(ended.status == .reauthorizationRequired && ended.credentialEnvelope == nil)
            for index in [0, 2] { #expect(try await links.connection(index).status == .active) }
        }
    }

    /// Nothing shows whether the token or the deployment is at fault, so the link stays and the app offers to authorize again.
    @Test
    func theOnlyLinkStaysAndCanBeAuthorizedAgain() async throws {
        try await TestApp.withApp { app, _ in
            let links = try await Links(count: 1, on: app)
            await links.authorization.setRefreshFailure(ProviderFailure.reauthorizationRequired)
            for _ in 0..<2 { #expect(try await !links.refresh(0)) }
            #expect(try await !links.connection(0).requiresReauthorization(at: Date()))
            try await links.ageRefusals()
            #expect(try await !links.refresh(0))
            let statuses = try await AuthContext.$current.withValue(links.participants[0]) { try await links.connections.statuses() }
            #expect(statuses.map(\.state) == [.active] && statuses.map(\.requiresReauthorization) == [true])

            let again = try await Links.link(links.registrationID, participant: links.participants[0], service: links.connections)
            #expect(again.id == links.ids[0] && again.state == .active && !again.requiresReauthorization)
            await links.authorization.setRefreshFailure(nil)
            #expect(try await links.refresh(0))
        }
    }
}
