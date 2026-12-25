//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Explicit authority and validator configuration for publication workflow tests.
enum PublicationWorkflowFixtures {
    static func withApp(
        token: TestApp.Token = .researcher(),
        storageProvider: any ObjectStorageProvider = InMemoryObjectStorageProvider(),
        validator: FHIRValidationClient? = nil,
        collectionCapacity: CollectionCapacityConfiguration = .standard,
        grantorAuthority: GrantorAuthorityProvider? = nil,
        browserDownloads: StudyExportBrowserDownloads.Configuration = .init(authorizeSession: { _ in }),
        _ test: @escaping @Sendable (Application, String?) async throws -> Void
    ) async throws {
        let authority = GrantorAuthorityProvider { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: [TestApp.researcherRole],
                groups: ["/Test Group/admin", "/Test Group/data-reader", "/Test Group/principal-investigator"]
            )
        }
        let effectiveValidator = validator ?? FHIRValidationClient(
            expectedIdentity: "sha256:" + String(repeating: "a", count: 64),
            sendForPurpose: { _, _ in
                Issue.record("These publication storage fixtures contain no questionnaires; unexpected resources must not skip validation")
                return (503, Data())
            }
        )
        try await TestApp.withApp(
            token: token,
            storageProvider: storageProvider,
            validator: effectiveValidator,
            grantorAuthority: grantorAuthority ?? authority,
            collectionCapacity: collectionCapacity,
            browserDownloads: browserDownloads,
            test
        )
    }

    /// Validates the current draft after approving its administration languages; approval rules have their own tests.
    static func validate(_ studyID: UUID, app: Application, token: String?) async throws -> TestingHTTPResponse {
        try await StudyFixtures.approveAdministrationLanguages(studyID: studyID, on: app.db)
        let study = try #require(try await Study.find(studyID, on: app.db))
        return try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/draft/validations", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
        })
    }

    static func publish(_ studyID: UUID, app: Application, token: String?) async throws -> TestingHTTPResponse {
        let validation = try await validate(studyID, app: app, token: token)
        try #require(validation.status == .created)
        let report = try validation.content.decode(Components.Schemas.StudyDraftValidation.self)
        let candidate = try #require(report.candidate)
        return try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/publish", beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(report.draftRevision)\"")
            try request.encodeJSONBody(Components.Schemas.StudyPublicationInput(validationId: candidate.id))
        })
    }
}
