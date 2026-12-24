// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import Testing
@testable import TroveServer


struct InferenceJSONPolicyTests {
    @Test(arguments: [
        #"{"currentKeyID":"test","current\u212aeyID":"alternate"}"#,
        #"{"current\u212aeyID":"alternate","currentKeyID":"test"}"#
    ])
    func keyringAliasesFailBeforeDecoding(_ json: String) throws {
        let data = Data(json.utf8)
        try StrictJSONDocument.validate(data, rejectCanonicalAliases: false)
        #expect(throws: (any Error).self) {
            try StrictJSONDocument.validate(data)
        }
        _ = try JSONDecoder().decode([String: String].self, from: data)
        #expect(throws: (any Error).self) {
            try InferenceJSON.decode([String: String].self, from: data)
        }
    }
}
