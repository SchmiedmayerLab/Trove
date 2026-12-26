//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient


/// Answers the requests of one recovery pass and checks each against the staged command.
actor TaskRecoveryHTTP: ClientTransport {
    private(set) var operations = [String]()
    private let command: TaskOutcomeCommand
    private let enrollment: Trove.Enrollment
    private let loseReply: Bool
    private let beforeRoster: @MainActor @Sendable () -> Void
    private var accepted: Components.Schemas.TaskFailureReceipt?

    init(
        command: TaskOutcomeCommand,
        enrollment: Trove.Enrollment,
        loseReply: Bool,
        beforeRoster: @escaping @MainActor @Sendable () -> Void
    ) {
        self.command = command
        self.enrollment = enrollment
        self.loseReply = loseReply
        self.beforeRoster = beforeRoster
    }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        operations.append(operationID)
        var task = command.session.assignment
        switch operationID {
        case Operations.StartTaskSession.id:
            try #require(request.method == .post && accepted == nil)
            let confirmed = try await confirmSession(request, body: body)
            return try reply(confirmed)
        case Operations.FailParticipantTask.id:
            try #require(request.path == "/participant/tasks/\(task.id)/failure")
            try checkIdentity(request)
            try #require(request.method == .post && accepted == nil)
            let receipt = try await failureReceipt(body)
            accepted = receipt
            if loseReply {
                throw URLError(.networkConnectionLost)
            }
            return try reply(receipt)
        case Operations.GetParticipantEnrollments.id:
            try #require(request.method == .get && body == nil)
            try #require(request.path == "/participant/enrollments")
            await beforeRoster()
            return try reply([enrollment])
        case Operations.GetParticipantTasks.id:
            try #require(request.path == "/participant/enrollments/\(enrollment.id)/tasks")
            try #require(request.method == .get && body == nil)
            try #require((accepted != nil) == loseReply)
            if let accepted {
                task.state = .failed
                task.version = accepted.version
            }
            return try reply(Components.Schemas.ParticipantTaskPage(
                snapshotVersion: task.version, items: [task], invalidated: [], checkpoint: UUID().uuidString
            ))
        case Operations.GetParticipantTaskReceipt.id:
            try checkIdentity(request)
            try #require(request.method == .get && body == nil)
            try #require(request.path == "/participant/tasks/\(task.id)/receipt")
            return try reply(#require(accepted))
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func failureReceipt(_ body: HTTPBody?) async throws -> Components.Schemas.TaskFailureReceipt {
        let body = try #require(body)
        let bytes = try await Data(collecting: body, upTo: 1024)
        let payload = try JSONDecoder().decode([String: String].self, from: bytes)
        let failed = try TroveDateTranscoder().decode(#require(payload["failedAt"]))
        let expected = ["failedAt": try TroveDateTranscoder().encode(failed)]
        try #require(payload == expected)
        try #require(command.payload == .failure(failedAt: failed))
        return .init(id: UUID().uuidString, taskId: command.taskID, sessionId: command.session.id.uuidString, version: 2, failedAt: failed)
    }

    private func confirmSession(_ request: HTTPRequest, body: HTTPBody?) async throws -> Components.Schemas.TaskSession {
        let session = command.session
        try #require(request.path == "/participant/tasks/\(session.assignment.id)/session")
        try #require(request.headerFields[.ifMatch] == "%22\(session.assignment.version)%22")
        let body = try #require(body)
        let bytes = try await Data(collecting: body, upTo: 1024)
        let payload = try JSONDecoder().decode([String: String].self, from: bytes)
        let expected = [
            "id": session.id.uuidString.lowercased(),
            "language": session.language.rawValue,
            "startedAt": try TroveDateTranscoder().encode(session.startedAt)
        ]
        try #require(payload == expected)
        let task = session.assignment
        return .init(
            id: session.id.uuidString,
            taskId: task.id,
            consentId: UUID().uuidString,
            language: session.language,
            startedAt: session.startedAt,
            performanceWindow: .init(start: task.opensAt, end: task.cutoffAt),
            subjectIdentifier: .init(system: "urn:trove:study:\(enrollment.studyId):participants", value: enrollment.id)
        )
    }

    private func checkIdentity(_ request: HTTPRequest) throws {
        let key = try #require(HTTPField.Name("Idempotency-Key"))
        try #require(request.headerFields[key] == command.idempotencyKey.uuidString.lowercased())
        try #require(request.headerFields[.ifMatch] == "%22\(command.session.id.uuidString.lowercased())%22")
    }

    private func reply(_ value: some Encodable) throws -> (HTTPResponse, HTTPBody?) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(value)))
    }
}
