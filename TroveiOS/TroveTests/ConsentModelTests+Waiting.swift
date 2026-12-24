//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import Trove
import TroveAPIClient


/// A submission waits while the server has not reached the start of a task that began before it.
extension ConsentModelTests {
    private static func settle(until condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    @Test
    func waitingSubmissionIsSentWithoutAnotherAction() async throws {
        let fixture = Fixture()
        fixture.delays = [15, 4]
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .waiting)
        #expect(model.pendingReview?.enrollmentID == fixture.enrollmentID)
        #expect(fixture.commands.isEmpty && fixture.retained.count == 1)
        for delay in [15.0, 4] {
            await Self.settle { fixture.endWait != nil }
            #expect(fixture.waits.last == delay)
            #expect(fixture.commands.isEmpty)
            let endWait = try #require(fixture.endWait)
            fixture.endWait = nil
            endWait.resume()
        }
        await Self.settle { model.phase == .accepted }
        #expect(model.phase == .accepted)
        #expect(fixture.commands.count == 1)
        #expect(fixture.retained.isEmpty)
    }

    @Test
    func anotherStudyIsUsableWhileOneSubmissionWaits() async throws {
        let fixture = Fixture()
        fixture.delays = [15]
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        await Self.settle { fixture.endWait != nil }
        let other = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: "Another study")
        await model.open(study: other, revision: 1, locale: "en-US")
        #expect(model.phase == .reviewing)
        await model.submit()
        #expect(model.phase == .accepted)
        #expect(fixture.commands.map(\.evidence.enrollmentID) == [other.enrollment])
        try #require(fixture.endWait).resume()
        await Self.settle { fixture.commands.count == 2 && fixture.retained.isEmpty }
        #expect(fixture.commands.map(\.evidence.enrollmentID) == [other.enrollment, fixture.enrollment])
        #expect(fixture.retained.isEmpty)
        #expect(model.phase == .accepted && model.matches(enrollment: other.enrollment))
    }

    @Test
    func accountChangeStopsAWaitingSubmission() async throws {
        let fixture = Fixture()
        fixture.delays = [15]
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        await Self.settle { fixture.endWait != nil }
        let account = try #require(fixture.session)
        fixture.session = .init(generation: UUID(), issuer: account.issuer, subject: "other")
        model.synchronizeSession()
        try #require(fixture.endWait).resume()
        await Self.settle { !fixture.commands.isEmpty }
        #expect(fixture.commands.isEmpty)
        #expect(fixture.retained.count == 1)
    }

    @Test
    func submissionLeftByAnEarlierRunIsSentOncePerSession() async {
        let fixture = Fixture()
        fixture.submissionError = .outcomeUnknown
        let before = fixture.model()
        await fixture.open(before)
        await before.submit()
        let after = fixture.model()
        await after.resume(enrollment: fixture.enrollment)
        await after.resume(enrollment: fixture.enrollment)
        #expect(fixture.commands.count == 2)
        #expect(fixture.retained.count == 1)
        fixture.submissionError = nil
        await after.resume(enrollment: fixture.enrollment, again: true)
        #expect(fixture.commands.count == 3)
        #expect(fixture.retained.isEmpty)
        #expect(after.phase == .idle)
    }
}
