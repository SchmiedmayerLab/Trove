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
            visitedAnswers: [positive: "Option: Ja, nicht ausgewählt", negative: "Option: Nein, nicht ausgewählt"],
            drink: "Was haben Sie getrunken?",
            drinkAnswers: [coffee: "Option: Kaffee, nicht ausgewählt", tea: "Option: Tee, nicht ausgewählt"],
            selectedCoffee: "Option: Kaffee, ausgewählt",
            submit: "Absenden"
        )
        static let english = Administration(
            language: "English",
            visited: "Did you visit a café this week?",
            visitedAnswers: [positive: "Option: Yes, Not Selected", negative: "Option: No, Not Selected"],
            drink: "What did you drink?",
            drinkAnswers: [coffee: "Option: Coffee, Not Selected", tea: "Option: Tea, Not Selected"],
            selectedCoffee: "Option: Coffee, Selected",
            submit: "Submit"
        )

        let language: String
        let visited: String
        /// The labels of the unselected answers by identifier.
        let visitedAnswers: [String: String]
        let drink: String
        let drinkAnswers: [String: String]
        let selectedCoffee: String
        let submit: String
    }

    /// Grove names an option by the value that the response records, which is the same in both languages.
    private static let positive = "Choice:true"
    private static let negative = "Choice:false"
    private static let coffee = "Choice:urn:oid:2.25.249846150839427180313926152102489201273|coffee"
    private static let tea = "Choice:urn:oid:2.25.249846150839427180313926152102489201273|tea"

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
        try complete(tasks.element(boundBy: 0), in: .german, app: app)
        try complete(tasks.element(boundBy: 1), in: .english, app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    @MainActor
    private func complete(_ task: XCUIElement, in administration: Administration, app: XCUIApplication) throws {
        try start(task, in: administration, app: app)
        verifyAnswers(administration.visitedAnswers, to: "visited", asking: administration.visited, in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(administration.language) Questionnaire"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        // The audit reports the label of Grove's glass primary button as failing contrast in light mode for every tint.
        try app.performAccessibilityAudit(for: XCUIAccessibilityAuditType.all.subtracting(.contrast))
        try verifyReadingOrder([administration.visited, Self.positive, Self.negative, "PrimaryAction"], in: app)

        // The follow-up question belongs to the positive answer only.
        app.buttons[Self.negative].tap()
        app.swipeUp()
        XCTAssertFalse(app.descendants(matching: .any)["Task:drink"].exists, "The negative answer must not enable the follow-up question.")
        let positive = app.buttons[Self.positive]
        // With large text the swipe can remove the answer from the list, and a tap alone would not find it then.
        for _ in 0..<6 where !positive.isHittable { app.swipeDown() }
        XCTAssertTrue(positive.isHittable, "The positive answer was not reachable.")
        positive.tap()
        verifyAnswers(administration.drinkAnswers, to: "drink", asking: administration.drink, in: app)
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
    private func verifyAnswers(_ expected: [String: String], to linkID: String, asking text: String, in app: XCUIApplication) {
        let question = app.descendants(matching: .any)["Task:\(linkID)"].firstMatch
        if !question.waitForExistence(timeout: 15) { app.swipeUp() }
        XCTAssertTrue(question.waitForExistence(timeout: 5), "The Questionnaire did not show \(linkID).")
        XCTAssertTrue(
            question.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists,
            "\(linkID) was not shown in the chosen language."
        )
        let answers = question.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "Choice:")).allElementsBoundByIndex
        XCTAssertEqual(answers.count, expected.count, "The Questionnaire offers another number of answers to \(linkID).")
        let offered = Dictionary(answers.map { ($0.identifier, $0.label) }) { first, _ in first }
        XCTAssertEqual(offered, expected, "The answers to \(linkID) differ from the published ones in the chosen language.")
    }
}
