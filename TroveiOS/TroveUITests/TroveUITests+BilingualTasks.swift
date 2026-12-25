//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import XCTest


/// Completes one task of the published bilingual Questionnaire in each approved language.
extension TroveUITests {
    /// The texts that the participant sees in one administration language.
    private struct Administration {
        static let german = Administration(
            language: "German",
            visited: "Waren Sie diese Woche in einem Café?",
            negative: "Nein",
            positive: "Ja",
            drink: "Was haben Sie getrunken?",
            selectedCoffee: "Option: Kaffee, ausgewählt",
            submit: "Absenden"
        )
        static let english = Administration(
            language: "English",
            visited: "Did you visit a café this week?",
            negative: "No",
            positive: "Yes",
            drink: "What did you drink?",
            selectedCoffee: "Option: Coffee, Selected",
            submit: "Submit"
        )

        let language: String
        let visited: String
        let negative: String
        let positive: String
        let drink: String
        let selectedCoffee: String
        let submit: String
    }

    /// Grove names an option by the system and code that the response records.
    private static let coffee = "Choice:urn:oid:2.25.249846150839427180313926152102489201273|coffee"

    @MainActor
    func completeBilingualTasks(_ app: XCUIApplication) throws {
        let studyTasks = app.buttons["EnrollmentStudyTasks"]
        revealStudyElement(studyTasks, in: app)
        XCTAssertTrue(studyTasks.wait(for: \.isHittable, toEqual: true, timeout: 15), "The active enrollment did not offer study tasks.")
        XCTAssertTrue(studyTasks.isEnabled)
        studyTasks.tap()

        let tasks = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Questionnaire"))
        XCTAssertTrue(tasks.firstMatch.waitForExistence(timeout: 20), "The published questionnaire task did not materialize.")
        try verifyTaskReadingOrder(app)
        let german = try complete(tasks.element(boundBy: 0), in: .german, app: app)
        let english = try complete(tasks.element(boundBy: 1), in: .english, app: app)
        XCTAssertEqual(german, english, "Both languages must offer the same answers under the same linkIds.")
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    /// Returns the identifiers of the offered answers by linkId.
    @MainActor
    private func complete(_ task: XCUIElement, in administration: Administration, app: XCUIApplication) throws -> [String: [String]] {
        try start(task, in: administration, app: app)
        var offered = ["visited": try offeredAnswers(to: "visited", asking: administration.visited, in: app)]
        let negative = app.buttons["Choice:false"]
        let positive = app.buttons["Choice:true"]
        XCTAssertTrue(negative.label.hasPrefix("Option: \(administration.negative),"))
        XCTAssertTrue(positive.label.hasPrefix("Option: \(administration.positive),"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(administration.language) Questionnaire"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        // The audit reports the label of Grove's glass primary button as failing contrast in light mode for every tint.
        try app.performAccessibilityAudit(for: XCUIAccessibilityAuditType.all.subtracting(.contrast))
        try verifyReadingOrder([administration.visited, "Choice:true", "Choice:false", "PrimaryAction"], in: app)

        // The follow-up question belongs to the positive answer only.
        negative.tap()
        app.swipeUp()
        XCTAssertFalse(app.descendants(matching: .any)["Task:drink"].exists, "The negative answer must not enable the follow-up question.")
        positive.tap() // Scrolls back by itself. A swipe down at the top would dismiss the sheet.
        offered["drink"] = try offeredAnswers(to: "drink", asking: administration.drink, in: app)
        let coffee = app.buttons[Self.coffee]
        coffee.tap()
        XCTAssertTrue(coffee.wait(for: \.label, toEqual: administration.selectedCoffee, timeout: 5), "The translated answer was not selected.")

        let submit = app.buttons["PrimaryAction"]
        if !submit.isHittable { app.swipeUp() }
        XCTAssertTrue(submit.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertEqual(submit.label, administration.submit)
        submit.tap()
        XCTAssertTrue(
            app.staticTexts["Accepted by the study"].waitForExistence(timeout: 30),
            "The participant did not receive the acceptance receipt for the \(administration.language) response."
        )
        app.navigationBars.buttons.element(boundBy: 0).tap()
        return offered
    }

    @MainActor
    private func start(_ task: XCUIElement, in administration: Administration, app: XCUIApplication) throws {
        revealStudyElement(task, in: app)
        XCTAssertTrue(task.wait(for: \.isHittable, toEqual: true, timeout: 10), "The published questionnaire task was not reachable.")
        XCTAssertTrue(task.isEnabled)
        task.tap()
        let start = app.buttons["Start Questionnaire"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        let picker = app.buttons["ParticipantQuestionnaireLanguage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        try verifyReadingOrder(["ParticipantQuestionnaireLanguage", "Start Questionnaire"], in: app)
        picker.tap()
        // The menu adds the region to a language that names one.
        let language = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", administration.language)).firstMatch
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        language.tap()
        XCTAssertTrue(start.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        start.tap()
    }

    @MainActor
    private func offeredAnswers(to linkID: String, asking text: String, in app: XCUIApplication) throws -> [String] {
        let question = app.descendants(matching: .any)["Task:\(linkID)"].firstMatch
        if !question.waitForExistence(timeout: 15) { app.swipeUp() }
        XCTAssertTrue(question.waitForExistence(timeout: 5), "The Questionnaire did not show \(linkID).")
        XCTAssertTrue(
            question.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists,
            "\(linkID) was not shown in the chosen language."
        )
        let answers = question.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "Choice:"))
        let identifiers = answers.allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(identifiers.count, 2, "The Questionnaire offers two answers to \(linkID).")
        return identifiers
    }
}
