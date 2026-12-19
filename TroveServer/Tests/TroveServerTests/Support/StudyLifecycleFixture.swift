// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


/// Drives the lifecycle through the researcher API, or sets a closed state directly for storage-level fixtures.
enum StudyLifecycleFixture {
    static func history(_ study: UUID, researcher: String?, on app: Application) async throws -> Components.Schemas.StudyLifecycleHistory {
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/lifecycle-transitions") { $0.bearerAuth(researcher) }
        try #require(response.status == .ok)
        return try TaskCompletionFixture.decode(Components.Schemas.StudyLifecycleHistory.self, from: response)
    }

    static func send(
        _ command: Components.Schemas.StudyLifecycleCommand,
        study: UUID,
        tag: String,
        researcher: String?,
        on app: Application,
        key: UUID = UUID(),
        reason: String = "Synthetic protocol decision"
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(study)/lifecycle-transitions") { request in
            request.bearerAuth(researcher)
            request.headers.replaceOrAdd(name: "If-Match", value: tag)
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: key.uuidString)
            try request.encodeJSONBody(Components.Schemas.StudyLifecycleTransitionInput(
                command: command, reason: reason, policyReference: "Protocol 4.2"
            ))
        }
    }

    /// Applies `command` to the current state and requires it to be recorded.
    @discardableResult
    static func apply(
        _ command: Components.Schemas.StudyLifecycleCommand, study: UUID, researcher: String?, on app: Application
    ) async throws -> Components.Schemas.StudyLifecycleTransitionReceipt {
        let tag = try await history(study, researcher: researcher, on: app).state.stateTag
        let response = try await send(command, study: study, tag: tag, researcher: researcher, on: app)
        try #require(response.status == .created)
        return try TaskCompletionFixture.decode(Components.Schemas.StudyLifecycleTransitionReceipt.self, from: response)
    }

    /// Closes data collection without the researcher API, for studies that storage fixtures publish directly.
    static func closeDataCollection(_ study: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let now = Date()
        try await sql.raw("""
            INSERT INTO study_lifecycles (study_id, version, recruitment_closed_at, data_collection_closed_at)
            VALUES (\(bind: study), 2, \(bind: now), \(bind: now))
            ON CONFLICT (study_id) DO UPDATE SET version = study_lifecycles.version + 1,
                paused_at = NULL, recruitment_closed_at = COALESCE(study_lifecycles.recruitment_closed_at, excluded.recruitment_closed_at),
                data_collection_closed_at = excluded.data_collection_closed_at
            WHERE study_lifecycles.data_collection_closed_at IS NULL
            """)
            .run()
    }

    static func participant(_ subject: String) -> AuthContext {
        .init(
            issuer: TestApp.participantIssuer,
            subject: subject,
            email: "\(subject)@example.test",
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
    }
}
