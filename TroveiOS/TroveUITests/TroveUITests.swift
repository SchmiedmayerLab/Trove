//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import XCTest


final class TroveUITests: XCTestCase {
    static let studyTitle = "Trove UI Test Study"
    private static let authenticationTimeout: TimeInterval = 60

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        let readinessURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/api/v0/groups"))
        let readinessResponse = try? await URLSession.shared.data(from: readinessURL).1 as? HTTPURLResponse
        try XCTSkipUnless(
            readinessResponse?.statusCode == 401,
            "The real-stack UI test runs only when the local protected API is available."
        )
    }

    @MainActor
    func launchAndSignIn() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append("--reset-authentication-state")
        app.launchEnvironment["TROVE_API_BASE_URL"] = "http://127.0.0.1:8080/api/v0"
        app.launchEnvironment["TROVE_KEYCLOAK_ISSUER"] = "http://localhost:8180/realms/trove"
        app.launch()

        let signIn = app.buttons["Sign in with Keycloak"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 20), "The app did not present its Keycloak sign-in action.")
        signIn.tap()

        let authenticationSession = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        XCTAssertTrue(
            authenticationSession.wait(for: .runningForeground, timeout: Self.authenticationTimeout),
            "The authentication session did not enter the foreground."
        )
        let username = authenticationSession.textFields["Email"]
        XCTAssertTrue(
            username.waitForExistence(timeout: Self.authenticationTimeout),
            "Keycloak did not present its username field."
        )
        enter("alice@example.com", into: username, in: authenticationSession)

        let passwordField = authenticationSession.secureTextFields["Password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5), "Keycloak did not present its password field.")
        focus(passwordField, in: authenticationSession)
        // Return submits the web form without relying on a button that the software keyboard can obscure.
        passwordField.typeText("password123\n") // Local development realm fixture; not a production credential.

        let studies = app.navigationBars["Studies"]
        XCTAssertTrue(studies.waitForExistence(timeout: 30), "The app did not reach the study list after sign-in.")
        return app
    }

    /// The keyboard can still be visible from the previously focused web field.
    @MainActor
    private func focus(_ field: XCUIElement, in application: XCUIApplication) {
        for _ in 0..<3 {
            field.tap()
            if field.wait(for: \.hasFocus, toEqual: true, timeout: 2) {
                XCTAssertTrue(
                    application.keyboards.firstMatch.waitForExistence(timeout: 10),
                    "The keyboard did not appear for the focused field."
                )
                return
            }
        }
        XCTFail("The Keycloak field did not acquire focus.")
    }

    /// Types into a readable field and retypes when the field did not retain the complete text.
    @MainActor
    private func enter(_ text: String, into field: XCUIElement, in application: XCUIApplication) {
        for _ in 0..<3 {
            focus(field, in: application)
            field.typeText(text)
            guard let entered = field.value as? String, entered != text else {
                return
            }
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: entered.count))
        }
        XCTFail("The field did not retain the typed text.")
    }

    @MainActor
    func testParticipantCanSignInEnrollAndWithdraw() async throws {
        let app = launchAndSignIn()

        let study = app.buttons.matching(identifier: Self.studyTitle).firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 20), "The seeded published study was not listed.")
        study.tap()

        let enroll = app.buttons["Enroll"]
        revealStudyElement(enroll, in: app)
        XCTAssertTrue(
            enroll.wait(for: \.isHittable, toEqual: true, timeout: 10),
            "The enrollment action was not reachable in the study details."
        )
        enroll.tap()
        let activeStatus = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Status, Active")
        ).firstMatch
        XCTAssertTrue(activeStatus.waitForExistence(timeout: 20), "Enrollment did not become active.")

        try reviewAndSubmitConsent(app)
        verifyHealthDataSetup(app, create: true)
        let bilingual = ProcessInfo.processInfo.environment["TROVE_UI_TEST_BILINGUAL"] == "1"
        if bilingual {
            try completeBilingualTasks(app)
        }
        try await reviewAndAdoptRevision(app)
        verifyHealthDataSetup(app, create: false)
        let closesCollection = ProcessInfo.processInfo.environment["TROVE_UI_TEST_COLLECTION_CLOSURE"] == "1"
        if closesCollection {
            try await verifyConfirmedCollectionClosure(app, includesSavedTasks: bilingual)
        }

        let withdraw = app.buttons["Withdraw from Study"]
        revealStudyElement(withdraw, in: app)
        XCTAssertTrue(withdraw.isHittable, "The withdrawal action was not reachable in the study details.")
        withdraw.tap()
        let confirmWithdrawal = withdrawalConfirmation(in: app)
        XCTAssertTrue(confirmWithdrawal.waitForExistence(timeout: 5), "The withdrawal confirmation was not shown.")
        confirmWithdrawal.tap()
        let withdrawnStatus = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", withdrawalStatus(closed: closesCollection))
        ).firstMatch
        revealStudyElement(withdrawnStatus, in: app, towardTop: true)
        XCTAssertTrue(withdrawnStatus.waitForExistence(timeout: 20), "Withdrawal was not reflected by the server.")

        verifyRestoredWithdrawal(app, closed: closesCollection)
    }

    @MainActor
    private func verifyHealthDataSetup(_ app: XCUIApplication, create: Bool) {
        app.tabBars.buttons["Health Data"].tap()
        let setup = app.buttons["Set Up This Device"]
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        if create {
            XCTAssertTrue(setup.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            setup.tap()
        }
        // Foreground collection may advance a restored source to its data access gate.
        // Both states require an existing registration; error and revoked states do not qualify.
        let ready = app.staticTexts.matching(NSPredicate(format: "label IN %@", [
            "This device is set up. You can review data access and sync available data.",
            "Review data access before syncing data from this device."
        ])).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 20), "The real participant source did not register or restore.")
        XCTAssertFalse(setup.isEnabled, "Restoration must not offer replacement registration.")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = create ? "Health Data Setup" : "Health Data Restored"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.tabBars.buttons["Studies"].tap()
    }
}
