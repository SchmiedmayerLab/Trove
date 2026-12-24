// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer


struct StudyProjectionJSONTests {
    /// The expected bytes follow `grove-canonical-json-v0`: only quotation marks, reverse solidi and control characters are escaped.
    @Test
    func writesStringsAndNamesInGroveCanonicalForm() throws {
        let value = "https://example.org/a \"b\" \\ \u{8}\t\n\u{C}\r\u{1}\u{1F} \u{7F} é 😀"
        let written = try StudyProjectionJSON.object(["a/b": .string(value)]).encoded()
        let expected = #"{"a/b":"https://example.org/a \"b\" \\ \b\t\n\f\r\u0001\u001f "# + "\u{7F} é 😀" + #""}"#
        #expect(String(decoding: written, as: UTF8.self) == expected)
        #expect(try StudyProjectionJSON.readCanonical(written)["a/b"]?.string == value)
    }

    /// Retained values keep their own tokens, because the server does not rewrite what a record already states.
    @Test
    func keepsRetainedTokens() throws {
        let retained = Data(#"{"url":"https:\/\/example.org","value":1.50}"#.utf8)
        #expect(try StudyProjectionJSON.readResult(retained).encoded() == retained)
    }
}
