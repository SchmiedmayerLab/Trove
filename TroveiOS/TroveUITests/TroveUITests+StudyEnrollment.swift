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
    private static var closedCollectionMessage: String {
        """
        The study has closed data collection. Submissions it had not received are no longer accepted. \
        Records still needed by other studies can still be sent.
        """
    }

    @MainActor
    func revealStudyElement(
        _ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false, swipeLimit: Int = 6
    ) {
        let studyDetails = app.collectionViews.firstMatch
        for _ in 0..<swipeLimit where !element.isHittable {
            if towardTop {
                studyDetails.swipeDown()
            } else {
                studyDetails.swipeUp()
            }
        }
    }

    @MainActor
    func reviewAndSubmitConsent(_ app: XCUIApplication, revision: Int = 1) throws {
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
        try verifyConsentReadingOrder(app, revision: revision)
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
        try reviewAndSubmitConsent(app, revision: 2)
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

    func withdrawalStatus(closed: Bool) -> String {
        closed ? "Status, Withdrawn and study collection closed" : "Status, Withdrawn"
    }

    @MainActor
    func withdrawalConfirmation(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", "Withdraw")).firstMatch
    }

    /// Exercise the new closure presentation before explicit withdrawal, using the same real-stack journey.
    @MainActor
    func verifyConfirmedCollectionClosure(_ app: XCUIApplication, includesSavedTasks: Bool) async throws {
        if includesSavedTasks {
            verifySavedTaskAccess(app, closed: false)
        }
        verifySavedCollectionBeforeClosure(app)
        try await StudyRevisionFixture.closeDataCollection(studyTitle: Self.studyTitle)

        // Fresh account-scoped discovery must restore the terminal state after relaunch.
        reopenStudy(app)
        let status = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Status, Study collection closed")
        ).firstMatch
        revealStudyElement(status, in: app)
        XCTAssertTrue(status.wait(for: \.isHittable, toEqual: true, timeout: 20))
        let message = app.staticTexts[Self.closedCollectionMessage]
        revealStudyElement(message, in: app)
        XCTAssertTrue(message.wait(for: \.isHittable, toEqual: true, timeout: 10))
        verifyNoPendingWithdrawal(in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Confirmed Study Collection Closure"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        verifyClosedEnrollmentControls(app)
        // Reviewing a historical receipt must leave the closed-only state intact.
        revealStudyElement(status, in: app, towardTop: true, swipeLimit: 12)
        if !status.isHittable {
            revealStudyElement(status, in: app, swipeLimit: 12)
        }
        XCTAssertTrue(status.wait(for: \.isHittable, toEqual: true, timeout: 10))
        revealStudyElement(message, in: app)
        XCTAssertTrue(message.wait(for: \.isHittable, toEqual: true, timeout: 10))
        verifyNoPendingWithdrawal(in: app)

        verifySavedCollectionAfterClosure(app)
        // Leave the participant on the enrolled study for the original explicit withdrawal and receipt checks.
        if includesSavedTasks {
            verifySavedTaskAccess(app, closed: true)
        } else {
            app.tabBars.buttons["Studies"].tap()
        }
    }

    /// The enrollment form is lazy. Inspect overlapping viewports from the closure
    /// message through the consent section to the explicit withdrawal action.
    @MainActor
    private func verifyClosedEnrollmentControls(_ app: XCUIApplication) {
        let form = app.collectionViews.firstMatch
        let consent = app.buttons["Review Consent"]
        let withdraw = app.buttons["Withdraw from Study"]
        let tasks = app.buttons["EnrollmentStudyTasks"]
        var sawEnabledConsent = false
        for _ in 0..<16 {
            XCTAssertFalse(tasks.exists, "Closed enrollment must no longer offer new task work.")
            verifyNoPendingWithdrawal(in: app)
            if consent.isHittable && consent.isEnabled { sawEnabledConsent = true }
            if withdraw.isHittable { break }
            dragOverlappingViewport(form)
        }
        XCTAssertTrue(
            sawEnabledConsent || (consent.isHittable && consent.isEnabled),
            "The historical consent control must remain enabled and reachable."
        )
        XCTAssertTrue(withdraw.isHittable && withdraw.isEnabled, "Explicit withdrawal must remain available after closure.")
        XCTAssertFalse(tasks.exists, "Closed enrollment must no longer offer new task work.")
        verifyNoPendingWithdrawal(in: app)
        for _ in 0..<16 where !consent.isHittable {
            dragOverlappingViewport(form, towardTop: true)
        }
        verifyHistoricalConsentReceipt(app, review: consent)
    }

    /// A short, slow drag with a hold avoids skipping a lazily loaded row.
    @MainActor
    private func dragOverlappingViewport(_ container: XCUIElement, towardTop: Bool = false) {
        let start = towardTop ? 0.4 : 0.8
        let end = towardTop ? 0.8 : 0.4
        container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start)).press(
            forDuration: 0.05,
            thenDragTo: container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: end)),
            withVelocity: .slow,
            thenHoldForDuration: 0.2
        )
    }

    @MainActor
    private func verifyNoPendingWithdrawal(in app: XCUIApplication) {
        let pending = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Collection has stopped on this device.")
        ).firstMatch
        XCTAssertFalse(pending.exists, "Confirmed collection closure must not be presented as a local pending withdrawal.")
        // Verify the actual confirmation action, distinct from Withdraw from Study.
        XCTAssertFalse(withdrawalConfirmation(in: app).exists)
    }

    @MainActor
    private func savedCollectionRows(in app: XCUIApplication) -> XCUIElementQuery {
        app.collectionViews.firstMatch.cells.containing(.staticText, identifier: Self.studyTitle)
    }

    @MainActor
    private func savedEnrollmentEnd(in row: XCUIElement) -> XCUIElement {
        row.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Enrollment ends")).firstMatch
    }

    @MainActor
    private func verifySavedCollectionBeforeClosure(_ app: XCUIApplication) {
        app.tabBars.buttons["Health Data"].tap()
        XCTAssertTrue(app.navigationBars["Health Data"].waitForExistence(timeout: 15))
        let title = app.staticTexts[Self.studyTitle]
        revealStudyElement(title, in: app, swipeLimit: 12)
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 20))
        let rows = savedCollectionRows(in: app)
        XCTAssertEqual(rows.count, 1)
        let row = rows.firstMatch
        let end = savedEnrollmentEnd(in: row)
        revealStudyElement(end, in: app, swipeLimit: 12)
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 10), "The finite-enrollment fixture must first retain its plan.")
        let active = row.staticTexts["Using your saved study settings."]
        revealStudyElement(active, in: app, swipeLimit: 12)
        XCTAssertTrue(active.wait(for: \.isHittable, toEqual: true, timeout: 10))
        app.tabBars.buttons["Studies"].tap()
    }

    @MainActor
    private func verifySavedCollectionAfterClosure(_ app: XCUIApplication) {
        app.tabBars.buttons["Health Data"].tap()
        XCTAssertTrue(app.navigationBars["Health Data"].waitForExistence(timeout: 15))
        // A sync requests complete collection authority; the ordinary status refresh alone does not replace saved plans.
        let sync = app.buttons["Sync Available Data"]
        revealStudyElement(sync, in: app)
        XCTAssertTrue(sync.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        XCTAssertTrue(sync.isHittable)
        sync.tap()
        let title = app.staticTexts[Self.studyTitle]
        revealStudyElement(title, in: app, swipeLimit: 12)
        XCTAssertTrue(title.wait(for: \.isHittable, toEqual: true, timeout: 20))
        let rows = savedCollectionRows(in: app)
        let row = rows.firstMatch
        let message = row.staticTexts[Self.closedCollectionMessage]
        revealStudyElement(message, in: app, swipeLimit: 12)
        XCTAssertTrue(message.wait(for: \.isHittable, toEqual: true, timeout: 20))
        // Anchor the query at the retained study row. The saved-plan row alone renders its finite enrollment end.
        revealStudyElement(title, in: app, towardTop: true, swipeLimit: 12)
        XCTAssertTrue(title.isHittable)
        XCTAssertTrue(
            savedEnrollmentEnd(in: row).wait(for: \.exists, toEqual: false, timeout: 20),
            "Complete collection discovery must remove the saved plan while the confirmed closed enrollment stays visible."
        )
        XCTAssertEqual(rows.count, 1, "The closed enrollment must have exactly one row.")
        XCTAssertFalse(app.staticTexts["No saved collection settings on this device."].exists)
        verifyNoPendingWithdrawal(in: app)
        revealStudyElement(message, in: app, swipeLimit: 12)
        XCTAssertTrue(message.isHittable)
        XCTAssertFalse(savedEnrollmentEnd(in: row).exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Closed Enrollment After Saved Plan Removal"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    private func verifySavedTaskAccess(_ app: XCUIApplication, closed: Bool) {
        app.tabBars.buttons["Study Tasks"].tap()
        XCTAssertTrue(app.navigationBars["Study Tasks"].waitForExistence(timeout: 15))
        let study = app.buttons[Self.studyTitle]
        let reminders = app.buttons["Enable Task Reminders"]
        if closed {
            let empty = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No Saved Tasks")).firstMatch
            XCTAssertTrue(empty.waitForExistence(timeout: 20), "The closed study must disappear from saved task access.")
            XCTAssertFalse(study.exists)
            XCTAssertFalse(reminders.exists, "There must be no reminder action for the closed-only saved-task collection.")
        } else {
            revealStudyElement(study, in: app)
            XCTAssertTrue(study.wait(for: \.isHittable, toEqual: true, timeout: 15))
            XCTAssertTrue(study.isEnabled, "The saved study must allow access to tasks.")
            revealStudyElement(reminders, in: app)
            XCTAssertTrue(reminders.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(reminders.isEnabled, "Participants must be able to enable task reminders.")
        }
        app.tabBars.buttons["Studies"].tap()
    }

    @MainActor
    func verifyRestoredWithdrawal(_ app: XCUIApplication, closed: Bool = false) {
        reopenStudy(app)
        let withdrawnStatus = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", withdrawalStatus(closed: closed))
        ).firstMatch
        revealStudyElement(withdrawnStatus, in: app)
        XCTAssertTrue(withdrawnStatus.waitForExistence(timeout: 20), "Restart did not restore the server's withdrawn enrollment state.")
        let currentRevision = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Current revision, 2")).firstMatch
        revealStudyElement(currentRevision, in: app)
        XCTAssertTrue(currentRevision.exists)
        let review = app.buttons["Review Consent"]
        revealStudyElement(review, in: app)
        verifyHistoricalConsentReceipt(app, review: review)
        revealStudyElement(withdrawnStatus, in: app, towardTop: true)
        XCTAssertTrue(withdrawnStatus.exists, "Restoring a receipt must not reactivate enrollment.")
    }

    @MainActor
    private func verifyHistoricalConsentReceipt(_ app: XCUIApplication, review: XCUIElement) {
        XCTAssertTrue(review.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(review.isEnabled, "The historical consent control must remain enabled.")
        review.tap()
        let navigation = app.navigationBars["Consent Review"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 20))
        let confirmation = app.staticTexts["Consent Recorded"]
        XCTAssertTrue(
            confirmation.waitForExistence(timeout: 20),
            "The existing consent receipt must remain available."
        )
        XCTAssertTrue(app.staticTexts["Revision 2"].exists, "The receipt must identify the adopted revision.")
        XCTAssertFalse(app.buttons["Submit Consent"].exists, "A historical receipt must not create a new consent submission.")
        XCTAssertFalse(app.switches["ConsentForm:agree"].exists, "A historical receipt must not offer an agreement action.")
        // Consent Review uses a ScrollView, separate from the enrollment form.
        let receiptScroll = app.scrollViews.containing(.staticText, identifier: "Consent Recorded").firstMatch
        XCTAssertTrue(receiptScroll.waitForExistence(timeout: 10))
        for _ in 0..<16 where !confirmation.isHittable {
            dragOverlappingViewport(receiptScroll)
        }
        XCTAssertTrue(
            confirmation.wait(for: \.isHittable, toEqual: true, timeout: 10),
            "The historical receipt confirmation must be reachable."
        )
        let done = navigation.buttons["Done"]
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 10), "The consent toolbar must remain reachable.")
        XCTAssertTrue(done.isEnabled)
        done.tap()
        XCTAssertTrue(navigation.wait(for: \.exists, toEqual: false, timeout: 10))
    }
}
