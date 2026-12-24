//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Foundation
import Testing
@testable import TroveServer


struct AccountAttributeSettingsTests {
    @Test
    func settingsUseDefaultsAndRejectMalformedValues() throws {
        #expect(try AccountAttributeSettings.retentionSeconds(nil) == nil)
        #expect(try AccountAttributeSettings.retentionSeconds("3600") == 3600)
        for value in ["", "0", "59", " 60", "3600.5", "3153600001"] {
            #expect(throws: AccountAttributeSettings.ConfigurationError.invalidRetention) {
                try AccountAttributeSettings.retentionSeconds(value)
            }
        }
        let defaults = try AccountAttributeSettings(forwardSkewSeconds: nil, birthDateStudies: nil)
        #expect(defaults.forwardSkew == 300 && defaults.birthDateStudies.isEmpty)
        #expect(try AccountAttributeSettings(forwardSkewSeconds: "0", birthDateStudies: "").forwardSkew == 0)
        let first = UUID()
        let second = UUID()
        let configured = try AccountAttributeSettings(forwardSkewSeconds: "60", birthDateStudies: "\(first), \(second.uuidString.lowercased())")
        #expect(configured.birthDateStudies == [first, second])
        for skew in ["-1", "3601", "1.5", " 60", "x"] {
            #expect(throws: AccountAttributeSettings.ConfigurationError.invalidForwardSkew) {
                try AccountAttributeSettings(forwardSkewSeconds: skew, birthDateStudies: nil)
            }
        }
        for studies in [",", "\(first),", "\(first),invalid"] {
            #expect(throws: AccountAttributeSettings.ConfigurationError.invalidBirthDateStudies) {
                try AccountAttributeSettings(forwardSkewSeconds: nil, birthDateStudies: studies)
            }
        }
        #expect(try AccountAttributeSettings(forwardSkewSeconds: nil, birthDateStudies: nil).maximumObservations == 10_000)
        for maximum in ["0", "1000001", "x"] {
            #expect(throws: AccountAttributeSettings.ConfigurationError.invalidMaximumObservations) {
                try AccountAttributeSettings(forwardSkewSeconds: nil, birthDateStudies: nil, maximumObservations: maximum)
            }
        }
    }
}
