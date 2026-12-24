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

        let study = app.buttons.matching(identifier: "Daily Activity Study").firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 20))
        try capture("01-Studies", in: directory)

        study.tap()
        XCTAssertTrue(app.navigationBars["Daily Activity Study"].waitForExistence(timeout: 10))
        try capture("02-Study", in: directory)

        let enroll = app.buttons["Enroll"]
        reveal(enroll, in: app)
        enroll.tap()
        let withdraw = app.buttons["Withdraw from Study"]
        XCTAssertTrue(withdraw.waitForExistence(timeout: 20))
        let review = app.buttons["Review Consent"]
        reveal(review, in: app)
        review.tap()
        XCTAssertTrue(app.switches["ConsentForm:agree"].waitForExistence(timeout: 20))
        try capture("03-Consent", in: directory)

        app.buttons["Done"].tap()
        // A regular-width window shows the same tabs above the content instead of in a tab bar.
        let healthData = app.buttons["Health Data"].firstMatch
        XCTAssertTrue(healthData.waitForExistence(timeout: 10))
        healthData.tap()
        XCTAssertTrue(app.buttons["Set Up This Device"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        try capture("04-Health-Data", in: directory)
    }

    /// A form creates its rows while scrolling, so a short display does not have all of them at first.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        _ = element.waitForExistence(timeout: 5)
        for _ in 0..<5 where !(element.exists && element.isHittable) { app.swipeUp() }
        for _ in 0..<10 where !(element.exists && element.isHittable) { app.swipeDown() }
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
