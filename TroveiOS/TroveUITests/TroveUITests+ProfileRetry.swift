//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import XCTest


extension TroveUITests {
    @MainActor
    func testReturningAccountRetriesProfileAndReachesStudies() async throws {
        let fixture = try ParticipantReadFixture()
        defer { fixture.stop() }
        let app = try await launchReturningAccount(fixture)
        let retry = app.buttons["Retry loading profile"]

        let failedRetry = fixture.expectProfileLoad()
        retry.tap()
        await verifyPendingProfile(in: app, requested: failedRetry)
        try await fixture.finishProfileLoad(recover: false)
        verifyFailedProfile(in: app)

        let recoveredRetry = fixture.expectProfileLoad()
        retry.tap()
        await verifyPendingProfile(in: app, requested: recoveredRetry)
        let studyList = fixture.expectStudyList()
        try await fixture.finishProfileLoad(recover: true)

        let result = await XCTWaiter.fulfillment(of: [studyList], timeout: 15)
        XCTAssertEqual(result, .completed, "Profile recovery must start a study-list request.")
        XCTAssertTrue(app.navigationBars["Studies"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Trove UI Test Study"].waitForExistence(timeout: 20), "The restored account must be able to browse studies.")
        XCTAssertFalse(retry.exists)
    }

    @MainActor
    func testLogoutWhileProfileRetryIsPending() async throws {
        let fixture = try ParticipantReadFixture()
        defer { fixture.stop() }
        let app = try await launchReturningAccount(fixture)

        let requested = fixture.expectProfileLoad()
        app.buttons["Retry loading profile"].tap()
        await verifyPendingProfile(in: app, requested: requested)

        let logout = app.buttons["Logout"]
        if !logout.isHittable { app.swipeUp() }
        XCTAssertTrue(logout.waitForExistence(timeout: 5))
        logout.tap()
        let signIn = app.buttons["Sign in with Keycloak"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        try await fixture.finishProfileLoad(recover: true)

        let studiesVisible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true"),
            object: app.navigationBars["Studies"]
        )
        studiesVisible.isInverted = true
        let result = await XCTWaiter.fulfillment(of: [studiesVisible], timeout: 2)
        XCTAssertEqual(result, .completed, "A late profile must never reopen Studies after logout.")
        XCTAssertTrue(signIn.exists)
        XCTAssertFalse(app.buttons["Retry loading profile"].exists)
    }

    @MainActor
    private func launchReturningAccount(_ fixture: ParticipantReadFixture) async throws -> XCUIApplication {
        let baseURL = try await fixture.start()
        let app = launchAndSignIn()
        app.terminate()
        app.launchArguments.removeAll { $0 == "--reset-authentication-state" }
        app.launchEnvironment["TROVE_API_BASE_URL"] = baseURL

        let initialLoad = fixture.expectProfileLoad()
        app.launch()
        await verifyPendingProfile(in: app, requested: initialLoad)
        try await fixture.finishProfileLoad(recover: false)
        verifyFailedProfile(in: app)
        return app
    }

    @MainActor
    private func verifyPendingProfile(in app: XCUIApplication, requested: XCTestExpectation) async {
        let result = await XCTWaiter.fulfillment(of: [requested], timeout: 20)
        XCTAssertEqual(result, .completed, "The saved session must request its profile.")
        let loading = app.descendants(matching: .any).matching(identifier: "account-profile-loading").firstMatch
        XCTAssertTrue(loading.waitForExistence(timeout: 10), "A pending request must show its accessible loading status.")
        XCTAssertEqual(loading.label, "Loading your profile…")
        XCTAssertFalse(profileWarning(in: app).exists)
        let retry = app.buttons["Retry loading profile"]
        XCTAssertTrue(retry.exists)
        XCTAssertFalse(retry.isEnabled)
        XCTAssertFalse(app.navigationBars["Studies"].exists)
    }

    @MainActor
    private func verifyFailedProfile(in app: XCUIApplication) {
        XCTAssertTrue(profileWarning(in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Retry loading profile"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertFalse(app.buttons["Sign in with Keycloak"].exists, "A profile failure must preserve the saved session.")
    }

    @MainActor
    private func profileWarning(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts["Your profile has not loaded yet. Check your connection and try again."]
    }
}
