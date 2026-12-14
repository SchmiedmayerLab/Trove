// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Logging
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


struct StudyExportBrowserAuditLoggingTests {
    private final class Capture: Sendable {
        let auditInserts = Mutex<[[Logger.Metadata.Value]]>([])
    }

    private struct AuditLog: LogHandler {
        let capture: Capture
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .debug

        func log(event: LogEvent) {
            guard case .string(let sql)? = event.metadata?["sql"], sql.hasPrefix("INSERT INTO audit_events"),
                  case .array(let binds)? = event.metadata?["binds"] else {
                return
            }
            capture.auditInserts.withLock { $0.append(binds) }
        }

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
    }

    private static func verifyStoredIdentity(_ event: AuditEvent, on sql: any SQLDatabase) async throws {
        let row = try await sql.raw("""
                SELECT actor_issuer, actor_subject, initiator_issuer, initiator_subject, executing_client_id
                FROM audit_events WHERE id = \(bind: event.id)
            """)
            .first()
        let stored = try #require(row)
        let context = event.context
        let identityMatches = try stored.decode(column: "actor_issuer", as: String.self) == context.actor.issuer
            && stored.decode(column: "actor_subject", as: String.self) == context.actor.subject
            && stored.decode(column: "initiator_issuer", as: String?.self) == context.initiator?.issuer
            && stored.decode(column: "initiator_subject", as: String?.self) == context.initiator?.subject
            && stored.decode(column: "executing_client_id", as: String?.self) == context.executingClientID
        #expect(identityMatches)
    }

    @Test(arguments: [false, true])
    func realDisclosureAuditRedactsIdentityAndPreservesItsStoredValues(delegated: Bool) async throws {
        let capture = Capture()
        let logger = Logger(label: "browser-audit-privacy") { _ in AuditLog(capture: capture) }
        let issuer = "https://synthetic-browser-audit.example.test"
        let subject = "synthetic-browser-audit-subject"
        let client = "synthetic-browser-audit-client"
        let actor = AuditActor(issuer: issuer, subject: subject)
        let event = AuditEvent(
            context: .init(
                actor: actor,
                initiator: delegated ? actor : nil,
                executingClientID: client,
                delegationID: delegated ? UUID() : nil,
                applicationRevision: "test-revision"
            ),
            action: delegated ? .studyDraftDisclosure : .exportDisclosure,
            scope: .study(studyID: UUID(), groupID: UUID()),
            target: .init(id: UUID(), version: delegated ? "draft" : "browser-download-release")
        )
        try await TestApp.withApp(logger: logger) { app, _ in
            let database = app.db
            _ = try await database.transaction { try await AuditRepository.recordDisclosureIntent(event, on: $0) }
            let inserts = capture.auditInserts.withLock { $0 }
            let binds = try #require(inserts.first)
            #expect(inserts.count == 1)
            let marked = binds.filter { $0 == .string("[redacted]") }.count
            let leaks = binds.contains { field in
                [issuer, subject, client].contains { field.description.contains($0) }
            }
            #expect(marked == 5)
            #expect(!leaks)
            try await Self.verifyStoredIdentity(event, on: try #require(database as? any SQLDatabase))
        }
    }
}
