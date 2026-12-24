//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


extension ConsentModel {
    /// How long a submission waits for tasks that started moments ago, or nil when it can be sent.
    func startedTaskDelay(before command: PendingConsentCommand, for session: KeycloakSessionSnapshot) async throws -> TimeInterval? {
        if let transport {
            return try await transport.startedTaskDelay(command, session)
        }
        return try await api.startedTaskDelay(before: command, for: session)
    }

    func wait(_ delay: TimeInterval) async throws {
        if let transport {
            try await transport.wait(delay)
        } else {
            try await Task.sleep(for: .seconds(delay))
        }
    }

    func listReceipts(_ session: KeycloakSessionSnapshot, _ enrollment: String) async throws -> [Components.Schemas.ConsentRecordResponse] {
        if let transport {
            return try await transport.receipts(session, enrollment)
        }
        let client = try api.requireClient(for: session)
        return try Self.records(from: await client.getParticipantEnrollmentsEnrollmentIdConsents(.init(path: .init(enrollmentId: enrollment))))
    }

    func loadPresentation(
        _ session: KeycloakSessionSnapshot, _ enrollment: String, _ revision: Int, _ locale: String
    ) async throws -> Components.Schemas.ConsentPresentationResponse {
        if let transport {
            return try await transport.presentation(session, enrollment, revision, locale)
        }
        return try await api.requireClient(for: session).getParticipantEnrollmentsEnrollmentIdConsentPresentation(
            .init(path: .init(enrollmentId: enrollment), query: .init(locale: locale, revision: revision))
        ).ok.body.json
    }

    func loadPending(_ enrollment: UUID, for session: KeycloakSessionSnapshot) async throws -> PendingConsentCommand? {
        if let transport {
            return try await transport.loadPending(enrollment, session)
        }
        return try await api.pendingConsent(enrollment: enrollment, for: session)
    }

    func stage(_ command: PendingConsentCommand, for session: KeycloakSessionSnapshot) async throws {
        if let transport {
            try await transport.stage(command, session)
        } else {
            try await api.stageConsent(command, for: session)
        }
    }

    func resolve(
        _ command: PendingConsentCommand, receipt: Components.Schemas.ConsentRecordResponse?, for session: KeycloakSessionSnapshot
    ) async throws {
        if let transport {
            try await transport.resolve(command, receipt, session)
        } else {
            try await api.resolveConsent(command, receipt: receipt, for: session)
        }
    }

    func send(
        _ command: PendingConsentCommand, for session: KeycloakSessionSnapshot
    ) async throws -> Components.Schemas.ConsentRecordResponse {
        if let transport {
            return try await transport.submit(command, session)
        }
        let client = try api.requireClient(for: session, reauthenticateOnUnauthorized: true)
        return try Self.record(from: await client.postParticipantEnrollmentsEnrollmentIdConsents(command.input()))
    }
}
