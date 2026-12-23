//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import XCTest


extension TroveUITests {
    /// Attaches the screens that `scripts/capture-store-screenshots.sh` exports for the App Store.
    @MainActor
    func testStoreScreenshots() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["TROVE_STORE_SCREENSHOTS"] == "1",
            "The capture script runs this walk with its own study."
        )
        XCUIDevice.shared.orientation = .portrait
        let app = launchAndSignIn()

        let study = app.buttons.matching(identifier: "Daily Activity Study").firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 20))
        attachScreenshot(named: "01-Studies")

        study.tap()
        let enroll = app.buttons["Enroll"]
        XCTAssertTrue(enroll.waitForExistence(timeout: 10))
        attachScreenshot(named: "02-Study")

        enroll.tap()
        let review = app.buttons["Review Consent"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        if !review.isHittable { app.swipeUp() }
        review.tap()
        XCTAssertTrue(app.switches["ConsentForm:agree"].waitForExistence(timeout: 20))
        attachScreenshot(named: "03-Consent")

        app.buttons["Done"].tap()
        // The iPad shows the same tabs above the content instead of in a tab bar.
        let healthData = app.buttons["Health Data"].firstMatch
        XCTAssertTrue(healthData.waitForExistence(timeout: 10))
        healthData.tap()
        XCTAssertTrue(app.buttons["Set Up This Device"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        attachScreenshot(named: "04-Health-Data")
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot(), quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
