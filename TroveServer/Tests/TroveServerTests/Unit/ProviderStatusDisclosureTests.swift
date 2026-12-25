// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


struct ProviderStatusDisclosureTests {
    @Test(arguments: [
        ProviderConnectionService.Attempt.Outcome.waiting, .accepted, .noCurrentDemand, .transientFailure, .capacityExceeded,
        .sourceFailure, .authorizationChanged
    ])
    func attemptDisclosureHoldsOnlyTheSanitizedOutcome(_ outcome: ProviderConnectionService.Attempt.Outcome) throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let wire = Components.Schemas.ProviderConnectionAttempt(.init(outcome: outcome, nextAttempt: time))
        let encoded = try JSONEncoder().encode(wire)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(object.keys) == ["outcome", "nextAttempt"])
        #expect(object["outcome"] as? String == outcome.rawValue)
        #expect(try JSONDecoder().decode(Components.Schemas.ProviderConnectionAttempt.self, from: encoded).nextAttempt == time)
    }

    @Test
    func currentProgressAndHistoryAreSeparateFacts() throws {
        var status = ProviderConnectionService.Status(
            id: UUID(),
            registrationID: UUID(),
            sourceID: UUID(),
            state: .active,
            generation: 1,
            lastAttempt: nil,
            lastSuccessfulFetch: nil,
            acceptedThrough: nil,
            requiresReauthorization: false
        )
        let absent = try JSONEncoder().encode(Components.Schemas.ProviderConnection(status))
        let absentObject = try #require(JSONSerialization.jsonObject(with: absent) as? [String: Any])
        #expect(absentObject["connectionAttempt"] == nil && absentObject["history"] == nil && absentObject["acceptedThrough"] == nil)
        status.history = .failing
        status.attempt = .init(outcome: .accepted, nextAttempt: Date(timeIntervalSince1970: 1_800_000_000))
        let present = Components.Schemas.ProviderConnection(status)
        #expect(present.history == .failing && present.connectionAttempt?.outcome == .accepted && present.acceptedThrough == nil)
    }

    @Test
    func backoffIsCappedAndUnknownErrorsAreVisible() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func delay(_ failure: ProviderAttemptFailure, _ failures: Int) -> TimeInterval {
            failure.nextAttempt(failures: failures, now: now).timeIntervalSince(now)
        }
        #expect([1, 2, 6, 7, 1000].map { delay(.source, $0) } == [60, 120, 1920, 3600, 3600])
        #expect(delay(.transient(notBefore: now.addingTimeInterval(7200)), 1) == 7200)
        #expect(delay(.transient(notBefore: .distantFuture), 1) == 86_400)
        #expect(ProviderAttemptFailure.classify(ProviderFailure.transient) == .transient(notBefore: nil))
        #expect(ProviderAttemptFailure.classify(FHIRValidationClient.unavailable) == .transient(notBefore: nil))
        #expect(ProviderAttemptFailure.classify(ServerError.unexpectedError) == .source)
        #expect(ProviderAttemptFailure.classify(ProviderFailure.unavailable) == .source)
        #expect(ProviderAttemptFailure.classify(ProviderFailure.reauthorizationRequired) == .authority)
    }
}
