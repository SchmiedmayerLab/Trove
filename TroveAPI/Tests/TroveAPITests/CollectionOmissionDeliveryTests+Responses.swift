//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveAPIClient


extension CollectionOmissionDeliveryTests {
    @Test
    func closureForOneTargetSetDoesNotRemoveAnotherRowWithTheSameWireID() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let original = try Self.omission()
            let expanded = try Self.omission(consents: [DeliveryFixture.consentID, UUID()])
            let source = DeliveryFixture.sourceID
            let wireID = try original.submissionID(sourceID: source)
            let target = DeliveryFixture.consentID.uuidString.lowercased()
            let binding = "urn:trove:omission-closure:\(source.uuidString.lowercased()):\(wireID.uuidString.lowercased()):\(target)"
            let staleClosure = CollectionOmissionOutcome.refused(.init(title: "Data Collection Closed", status: 410, omissionClosure: binding))
            try await Self.stage([original, expanded], in: journal, cursor: Data([1]))
            let ids = try await journal.pendingOmissionIDs()
            let transport = OmissionTransport(behavior: .respond { _ in staleClosure })
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(try await journal.pendingOmissionIDs() == [ids[1]])
            guard case .waiting = try await journal.omissionStatus(for: ids[1]) else {
                Issue.record("The unrelated closure did not defer the expanded target set")
                return
            }

            await transport.configure(.boundClosure)
            _ = try await Self.drainer(journal, transport: transport, at: Self.start.addingTimeInterval(600)).drain()
            let submissions = await transport.submissions.flatMap(\.omissions)
            #expect(submissions == [original, expanded, expanded].map { $0.submission(id: wireID) })
            #expect(try await journal.pendingOmissionIDs().isEmpty)
        }
    }

    @Test
    func deferredOmissionWaitsForItsOwnRetryTime() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission()], in: journal, cursor: Data([1]))
            let transport = OmissionTransport(behavior: .respond { _ in
                .refused(.init(title: "Omission Unavailable", status: 503, retryAfter: 120))
            })
            _ = try await Self.drainer(journal, transport: transport).drain()
            let id = try #require(await journal.pendingOmissionIDs().first)
            #expect(try await journal.omissionStatus(for: id) == .waiting(until: Self.start.addingTimeInterval(120)))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func onlyExplicitInactiveInstallationRefusalsFenceTheSource(topLevel: Bool, inactive: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let original = try Self.omission()
            let expanded = try Self.omission(consents: [DeliveryFixture.consentID, UUID()])
            try await Self.stage([original, expanded], in: journal, cursor: Data([1]))
            let ids = try await journal.pendingOmissionIDs()
            let detail = inactive ? "Source installation is not active" : "The omission could not be retained"
            let transport = OmissionTransport(behavior: topLevel ? .status(409, detail: detail) : .respond { _ in
                .refused(.init(title: "Omission Rejected", status: 409, detail: detail))
            })
            _ = try await Self.drainer(journal, transport: transport).drain()
            // These rows share a wire ID, so separate requests would be needed while the source remains active.
            #expect(await transport.submissions.count == (inactive ? 1 : 2))
            #expect(try await journal.pendingOmissionIDs() == ids)
            for id in ids {
                #expect(try await journal.omissionStatus(for: id) == .blocked(.rejected(statusCode: 409)))
            }
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            let source = try await reopened.sourceSetup(for: DeliveryFixture.epoch)
            #expect(source.isRevoked == inactive)
            await reopened.close()
        }
    }
}
