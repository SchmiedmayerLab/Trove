//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CryptoKit
import Foundation
import GroveConsent
import GroveFoundation
import Testing
@testable import Trove
import TroveAPIClient


extension ConsentModelTests {
    @Test(arguments: [("en-GB", "en-US"), ("en-US", "de-DE")])
    func theConsentIsReviewedInTheLanguageTheServerSelected(profile: String, shown: String) async throws {
        let fixture = Fixture()
        let markdown = "---\ntitle: Consent \(shown)\n---\nText \(shown)"
        fixture.value.markdown = markdown
        fixture.value.presentation.locale = shown
        fixture.value.presentation.digest = SHA256.hash(data: Data(markdown.utf8)).map { String(format: "%02x", $0) }.joined()
        let model = fixture.model()
        await model.open(study: fixture.study, revision: 1, locale: profile)
        #expect(model.phase == .reviewing)
        #expect(model.reviewContext?.locale == shown)
        #expect(model.document?.metadata.title == "Consent \(shown)")
        await model.open(study: fixture.study, revision: 1, locale: profile)
        #expect(fixture.presentationLoads == 1)

        await model.submit()
        #expect(model.phase == .accepted)
        #expect(try #require(fixture.commands.first).evidence.presentation == fixture.value.presentation)
        #expect(model.receipt?.presentation?.locale == shown)
        #expect(model.reviewContext?.locale == shown)
    }

    @Test
    func aRecordedConsentIsConfirmedAfterTheProfileLanguageChanged() async throws {
        let fixture = Fixture()
        let original = fixture.model()
        await fixture.open(original)
        await original.submit()
        fixture.records = [try #require(original.receipt)]

        let restored = fixture.model()
        await restored.open(study: fixture.study, revision: 1, locale: "de-DE")
        #expect(restored.phase == .accepted)
        #expect(restored.receipt == original.receipt)
        #expect(restored.reviewContext?.locale == "en-US")
        #expect(fixture.presentationLoads == 1)
    }
}
