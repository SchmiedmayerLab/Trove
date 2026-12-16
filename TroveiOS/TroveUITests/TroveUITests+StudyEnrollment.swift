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
    func revealStudyElement(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        let studyDetails = app.collectionViews.firstMatch
        for _ in 0..<6 where !element.isHittable {
            if towardTop {
                studyDetails.swipeDown()
            } else {
                studyDetails.swipeUp()
            }
        }
    }

    @MainActor
    func reviewAndSubmitConsent(_ app: XCUIApplication, revision: Int = 1) {
        let review = app.buttons[revision == 1 ? "Review Consent" : "Review Revision \(revision)"]
        revealStudyElement(review, in: app)
        XCTAssertTrue(
            review.wait(for: \.isHittable, toEqual: true, timeout: 10),
            "The consent review action was not reachable in the study details."
        )
        review.tap()
        let agree = app.switches["ConsentForm:agree"]
        XCTAssertTrue(agree.waitForExistence(timeout: 20), "The exact consent presentation did not load.")
        XCTAssertTrue(app.staticTexts["Revision \(revision)"].exists)
        agree.tap()
        let firstName = app.textFields["Enter your first name…"]
        XCTAssertTrue(firstName.waitForExistence(timeout: 5))
        firstName.tap()
        firstName.typeText("Alice")
        let lastName = app.textFields["Enter your last name…"]
        lastName.tap()
        lastName.typeText("Participant\n")
        let signature = app.scrollViews["Signature Field"]
        XCTAssertTrue(signature.waitForExistence(timeout: 5))
        signature.swipeRight()
        let submit = app.buttons["Submit Consent"]
        if !submit.isHittable { app.swipeUp() }
        XCTAssertTrue(submit.isEnabled, "Real consent controls did not become complete.")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Consent Recorded"].waitForExistence(timeout: 30), "Consent acceptance was not confirmed.")
        app.buttons["Done"].tap()
    }

    @MainActor
    func reviewAndAdoptRevision(_ app: XCUIApplication) async throws {
        try await StudyRevisionFixture.publishSecondRevision(studyTitle: Self.studyTitle)
        if ProcessInfo.processInfo.environment["TROVE_UI_TEST_UNSUPPORTED_REVISION"] == "1" {
            try await verifyUnsupportedRevision(app)
        }
        reopenStudy(app)
        let currentRevision = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Current revision, 1")).firstMatch
        revealStudyElement(currentRevision, in: app)
        XCTAssertTrue(currentRevision.waitForExistence(timeout: 10), "Publication must not automatically advance enrollment.")
        let review = app.buttons["Review Revision 2"]
        revealStudyElement(review, in: app)
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        review.tap()
        XCTAssertTrue(app.staticTexts["Study Consent — Revision 2"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Submitting this consent will update your enrollment to revision 2."].exists)
        app.buttons["Done"].tap()
        revealStudyElement(currentRevision, in: app, towardTop: true)
        XCTAssertTrue(currentRevision.exists, "Dismissing a review must not adopt its revision.")
        // A restart before submission keeps the acknowledged revision and offers the newer one again.
        reopenStudy(app)
        revealStudyElement(currentRevision, in: app)
        XCTAssertTrue(currentRevision.waitForExistence(timeout: 10), "Restart must restore the acknowledged revision.")
        revealStudyElement(review, in: app)
        XCTAssertTrue(review.waitForExistence(timeout: 10), "Restart must restore the server's revision offer.")
        reviewAndSubmitConsent(app, revision: 2)
        let adoptedRevision = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Current revision, 2")).firstMatch
        revealStudyElement(adoptedRevision, in: app, towardTop: true)
        XCTAssertTrue(adoptedRevision.waitForExistence(timeout: 20), "Accepted consent did not advance the displayed enrollment revision.")
        XCTAssertFalse(app.buttons["Review Revision 2"].exists, "An adopted revision must no longer be offered as an update.")
    }

    @MainActor
    private func verifyUnsupportedRevision(_ app: XCUIApplication) async throws {
        let fixture = try ParticipantReadFixture(scenario: .unsupportedRevision)
        let originalBaseURL = app.launchEnvironment["TROVE_API_BASE_URL"]
        defer {
            app.launchEnvironment["TROVE_API_BASE_URL"] = originalBaseURL
            fixture.stop()
        }
        app.launchEnvironment["TROVE_API_BASE_URL"] = try await fixture.start()
        let studies = fixture.expectStudyList()
        let enrollments = fixture.expectEnrollmentList()
        let offer = fixture.expectRevisionOffer()
        relaunch(app)
        let studiesResult = await XCTWaiter.fulfillment(of: [studies], timeout: 20)
        XCTAssertEqual(studiesResult, .completed, "The restored account did not load the study list through the fixture.")
        openRestoredStudy(in: app)
        let enrollmentsResult = await XCTWaiter.fulfillment(of: [enrollments], timeout: 20)
        XCTAssertEqual(enrollmentsResult, .completed, "The app did not load its current enrollment through the fixture.")
        let current = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Current revision, 1")).firstMatch
        revealStudyElement(current, in: app)
        XCTAssertTrue(current.exists, "An unsupported revision must leave the participant on revision 1.")
        revealStudyElement(app.buttons["Review Consent"], in: app)
        let offerResult = await XCTWaiter.fulfillment(of: [offer], timeout: 20)
        XCTAssertEqual(offerResult, .completed, "The app did not load the incompatible revision offer.")
        XCTContext.runActivity(named: "Refuse Unsupported Revision") { _ in
            let unsupported = app.staticTexts[
                "This version of the app cannot run revision 2. Your enrollment stays at revision 1."
            ]
            revealStudyElement(unsupported, in: app)
            XCTAssertTrue(unsupported.waitForExistence(timeout: 15), "The app did not explain the incompatible revision.")
            XCTAssertFalse(app.buttons["Review Revision 2"].exists, "An incompatible revision must not offer consent.")
        }
    }

    @MainActor
    private func reopenStudy(_ app: XCUIApplication) {
        relaunch(app)
        openRestoredStudy(in: app)
    }

    @MainActor
    private func relaunch(_ app: XCUIApplication) {
        app.terminate()
        app.launchArguments.removeAll { $0 == "--reset-authentication-state" }
        app.launch()
    }

    @MainActor
    private func openRestoredStudy(in app: XCUIApplication) {
        let studies = app.navigationBars["Studies"]
        XCTAssertTrue(studies.waitForExistence(timeout: 30), "The app did not restore its authenticated session after restart.")
        let study = app.buttons.matching(identifier: Self.studyTitle).firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 20), "The study list did not reload for the restored session.")
        study.tap()
    }

    @MainActor
    func verifyRestoredWithdrawal(_ app: XCUIApplication) {
        reopenStudy(app)
        let withdrawnStatus = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Status, Withdrawn")
        ).firstMatch
        revealStudyElement(withdrawnStatus, in: app)
        XCTAssertTrue(withdrawnStatus.waitForExistence(timeout: 20), "Restart did not restore the server's withdrawn enrollment state.")
        let currentRevision = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Current revision, 2")).firstMatch
        revealStudyElement(currentRevision, in: app)
        XCTAssertTrue(currentRevision.exists)
        let review = app.buttons["Review Consent"]
        revealStudyElement(review, in: app)
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        review.tap()
        XCTAssertTrue(
            app.staticTexts["Consent Recorded"].waitForExistence(timeout: 20),
            "Restart did not restore the existing consent receipt after withdrawal."
        )
        XCTAssertFalse(app.buttons["Submit Consent"].exists, "A historical receipt must not create a new consent submission.")
        XCTAssertTrue(app.staticTexts["Revision 2"].exists, "Restoration must identify the adopted revision's receipt.")
        app.buttons["Done"].tap()
        revealStudyElement(withdrawnStatus, in: app, towardTop: true)
        XCTAssertTrue(withdrawnStatus.exists, "Restoring a receipt must not reactivate enrollment.")
    }
}
