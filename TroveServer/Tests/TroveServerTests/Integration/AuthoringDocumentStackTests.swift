// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Fluent
import Foundation
import Testing
@testable import TroveServer
import Vapor


struct AuthoringDocumentStackTests {
    private static let memberships = ["/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    @Test(.enabled(
        if: Environment.get("TROVE_TEST_AUTHORING_WORKER_SOCKET") != nil,
        "Requires the restricted authoring worker and official validator"
    ))
    func signedCLIExtractsReviewsAndApplies() async throws {
        let socket = try #require(Environment.get("TROVE_TEST_AUTHORING_WORKER_SOCKET"))
        let fingerprint = try #require(Environment.get("AUTHORING_EXTRACTOR_SHA256"))
        let endpoint = try #require(Environment.get("FHIR_VALIDATOR_URL").flatMap(URL.init(string:)))
        try #require(socket.hasPrefix("/") && fingerprint.wholeMatch(of: #/[0-9a-f]{64}/#) != nil)
        try #require(endpoint.scheme == "http" && endpoint.host == "127.0.0.1" && endpoint.path == "/validate")
        try #require(Environment.get("TROVE_REQUIRE_FULL_VALIDATOR") == "1")
        try #require(Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "This replay requires disposable SQLite")

        let repository = AuthoringJobTests.fixtures
            .appending(path: "../../../..", directoryHint: .isDirectory)
            .standardized
        let extractor = AuthoringExtractor(client: .shared, socket: socket)
        let authority = GrantorAuthorityProvider { actor in
            .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: Self.memberships)
        }
        try await TestApp.withApp(
            token: .researcher(groups: Self.memberships), grantorAuthority: authority, authoringExtractor: extractor
        ) { app, token in
            _ = try await GroupFixtures.createGroup(on: app.db)
            let bearer = try #require(token)
            try await SyntheticStudyExportCLI.withConfigured(on: app) { cli in
                let executable = try #require(cli)
                try await executable.verifyDocumentAuthoring(in: repository, fingerprint: fingerprint, bearer: bearer)
            }
        }
    }
}
