//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// The names and icons of teams that Trove creates or changes.
enum TeamSettings {
    /// The icon of a team that names none.
    static let defaultIcon = "tree-pine"
    /// Control and format characters and line and paragraph separators, which would let two names look the same.
    private static let invisibleCategories: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]

    /// The name as Trove stores it: without surrounding white space and in Unicode NFC. Refuses an empty name and a
    /// name of more than 100 Unicode scalars after trimming and normalization. Refuses a slash, a control character, a
    /// line or paragraph separator, a space other than U+0020, and two spaces in a row. Refuses input with a format
    /// character or a default ignorable code point anywhere, also where trimming would remove it, because such names
    /// look like other names.
    static func name(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...100).contains(name.unicodeScalars.count), !name.contains("  "),
              !input.unicodeScalars.contains(where: { $0.properties.generalCategory == .format || $0.properties.isDefaultIgnorableCodePoint }),
              !name.unicodeScalars.contains(where: Self.isRefused) else {
            throw ServerError.badRequest("Team names have 1 to 100 visible characters, single spaces and no slash")
        }
        return name
    }

    private static func isRefused(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return scalar == "/" || invisibleCategories.contains(category) || (category == .spaceSeparator && scalar != " ")
    }

    /// An icon name of the dashboard's icon set: lowercase ASCII letters and digits in groups joined by single hyphens,
    /// at most 64 characters.
    static func icon(_ input: String) throws -> String {
        let letters = UInt8(ascii: "a")...UInt8(ascii: "z")
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let groups = input.utf8.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard (1...64).contains(input.utf8.count),
              groups.allSatisfy({ group in !group.isEmpty && group.allSatisfy { letters.contains($0) || digits.contains($0) } }) else {
            throw ServerError.badRequest("Team icons are names of the dashboard's icon set")
        }
        return input
    }

    /// Whether two team names are the same in Unicode NFC. Stored names compare by their exact bytes, so without this
    /// check canonically equivalent spellings could name two teams.
    static func collide(_ lhs: String, _ rhs: String) -> Bool {
        lhs.precomposedStringWithCanonicalMapping.utf8.elementsEqual(rhs.precomposedStringWithCanonicalMapping.utf8)
    }
}
