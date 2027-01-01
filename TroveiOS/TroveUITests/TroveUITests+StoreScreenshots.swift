//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import XCTest


extension TroveUITests {
    /// Shows the screens that `fastlane screenshots` captures for the App Store.
    @MainActor
    func testStoreScreenshots() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["TROVE_STORE_SCREENSHOTS"] else {
            throw XCTSkip("Run fastlane screenshots.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        XCUIDevice.shared.orientation = environment["TROVE_STORE_ORIENTATION"] == "landscape" ? .landscapeLeft : .portrait
        let app = launchAndSignIn()

        // The label of a row contains the title and the description of the study.
        let study = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Daily Activity Study,")).firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 60))
        try capture("01-Studies", in: directory)

        study.tap()
        XCTAssertTrue(app.navigationBars["Daily Activity Study"].waitForExistence(timeout: 30))
        // The button replaces a progress indicator once the enrollment state has loaded. A short display has it off screen,
        // so the walk requires it and then returns to the top of the study for the capture.
        let enroll = app.buttons["Enroll"]
        reveal(enroll, in: app)
        XCTAssertTrue(enroll.wait(for: \.isEnabled, toEqual: true, timeout: 60))
        reveal(app.staticTexts["Summary"], in: app)
        app.collectionViews.firstMatch.swipeDown(velocity: .fast)
        try capture("02-Study", in: directory)

        reveal(enroll, in: app)
        enroll.tap()
        XCTAssertTrue(enroll.waitForNonExistence(timeout: 60))
        // Enrolling adds sections above the button, which can move the consent off the screen.
        let review = app.buttons["Review Consent"]
        reveal(review, in: app)
        XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 60))
        review.tap()
        XCTAssertTrue(app.switches["ConsentForm:agree"].waitForExistence(timeout: 60))
        try capture("03-Consent", in: directory)

        app.buttons["Done"].tap()
        // A regular-width window shows the same tabs above the content instead of in a tab bar.
        let healthData = app.buttons["Health Data"].firstMatch
        XCTAssertTrue(healthData.waitForExistence(timeout: 30))
        XCTAssertTrue(healthData.wait(for: \.isHittable, toEqual: true, timeout: 30))
        healthData.tap()
        let setUp = app.buttons["Set Up This Device"]
        XCTAssertTrue(setUp.waitForExistence(timeout: 30))
        XCTAssertTrue(setUp.wait(for: \.isEnabled, toEqual: true, timeout: 60))
        // The saved settings load separately from the setup state. The example account has none on this device.
        XCTAssertTrue(app.staticTexts["No saved collection settings on this device."].waitForExistence(timeout: 60))
        try capture("04-Health-Data", in: directory)
        // The example stack offers no wearable service, so the section appears only after a failed refresh. This checks
        // the moment after the capture; it does not wait for the refresh to finish.
        XCTAssertFalse(app.staticTexts["Wearable Services"].exists, "The wearable connections could not be loaded.")
    }

    /// A form creates its rows while scrolling, so a short display does not have all of them at first.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        _ = element.waitForExistence(timeout: 10)
        // On the inner display of the iPhone Duo, a swipe on the application itself goes to the outer one.
        let form = app.collectionViews.firstMatch
        for _ in 0..<8 where !(element.exists && element.isHittable) { form.swipeUp(velocity: .slow) }
        for _ in 0..<16 where !(element.exists && element.isHittable) { form.swipeDown(velocity: .slow) }
        XCTAssertTrue(element.exists && element.isHittable, "The screen does not offer \(element).")
    }

    /// The lane writes the image when it finds the marker. The screen stays as it is until then.
    @MainActor
    private func capture(_ name: String, in directory: URL) throws {
        // Lets the navigation and scroll indicators settle.
        sleep(2)
        try Data().write(to: directory.appendingPathComponent("\(name).ready"))
        let image = directory.appendingPathComponent("\(name).png")
        let written = NSPredicate { _, _ in FileManager.default.fileExists(atPath: image.path) }
        let expectation = XCTNSPredicateExpectation(predicate: written, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 60), .completed, "The lane did not capture \(name).")
    }
}
