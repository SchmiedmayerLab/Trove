//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import XCTest


/// Checks the order in which the accessibility tree lists the elements. It does not run VoiceOver.
extension TroveUITests {
    @MainActor
    private static func descendants(of element: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
        element.children.flatMap { [$0] + descendants(of: $0) }
    }

    @MainActor
    private static func texts(of element: any XCUIElementSnapshot) -> [String] {
        [element.identifier, element.label, element.placeholderValue ?? "", element.value as? String ?? ""]
    }

    /// Each expected text must first appear after the one before it.
    @MainActor
    func verifyReadingOrder(_ expected: [String], in container: XCUIElement) throws {
        let elements = Self.descendants(of: try container.snapshot()).map(Self.texts)
        let positions = expected.map { text in
            elements.firstIndex { $0.contains { $0.contains(text) } }
        }
        let missing = zip(expected, positions).filter { $0.1 == nil }.map(\.0)
        XCTAssertEqual(missing, [], "The screen does not expose every element.")
        let found = positions.compactMap(\.self)
        XCTAssertTrue(zip(found, found.dropFirst()).allSatisfy { $0 < $1 }, "Read out of order: \(zip(expected, found).map { "\($1) \($0)" })")
    }

    @MainActor
    func verifyConsentReadingOrder(_ app: XCUIApplication, revision: Int) throws {
        let update = revision == 1 ? [] : ["Submitting this consent will update your enrollment to revision \(revision)."]
        try verifyReadingOrder(
            ["Revision \(revision)", "Document Language", "Consent applies to this revision and language only."] + update + [
                "Study Consent", "synthetic study consent.", "ConsentForm:agree", "Enter your first name…", "Enter your last name…",
                "Signature Field", "Submit Consent"
            ],
            in: app.scrollViews.containing(.staticText, identifier: "Revision \(revision)").firstMatch
        )
    }

    /// The task rows must be read from top to bottom, each with its due time after its name.
    @MainActor
    func verifyTaskReadingOrder(_ app: XCUIApplication) throws {
        let rows = Self.descendants(of: try app.collectionViews.firstMatch.snapshot()).filter {
            $0.elementType == .button && $0.label.hasPrefix("Questionnaire")
        }
        XCTAssertGreaterThan(rows.count, 1, "The daily schedule must list several tasks.")
        XCTAssertTrue(rows.allSatisfy { $0.label.contains("Due ") })
        XCTAssertEqual(rows.map(\.frame.minY), rows.map(\.frame.minY).sorted())
    }
}
