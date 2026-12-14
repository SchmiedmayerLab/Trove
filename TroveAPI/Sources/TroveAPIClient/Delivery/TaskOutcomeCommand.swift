// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import OpenAPIRuntime
import TroveAPITypes


/// One device-authored outcome for the retained assignment and session.
public struct TaskOutcomeCommand: Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        case completion(response: Data)
        case failure(failedAt: Date)
    }

    public enum Request: Sendable {
        case completion(Operations.CompleteParticipantTask.Input)
        case failure(Operations.FailParticipantTask.Input)
    }

    public enum Receipt: Sendable {
        case completion(Components.Schemas.TaskCompletionReceipt)
        case failure(Components.Schemas.TaskFailureReceipt)
    }

    public let idempotencyKey: UUID
    public let session: OfflineTaskSession
    public let payload: Payload

    public var taskID: String { session.assignment.id }

    var sessionTag: String { "\"\(session.id.uuidString.lowercased())\"" }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isInWindow(_ instant: Date, session: OfflineTaskSession, cutoff: Date?) -> Bool {
        let wholeStart = Date(timeIntervalSinceReferenceDate: session.startedAt.timeIntervalSinceReferenceDate.rounded(.down))
        return instant >= max(session.assignment.opensAt, wholeStart) && (cutoff.map { instant < $0 } ?? true)
    }

    private static func acknowledgement(id: String, receipt: some Encodable) throws -> Data? {
        guard let id = UUID(uuidString: id) else {
            return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var value = Data(id.uuidString.lowercased().utf8)
        value.append(contentsOf: SHA256.hash(data: try encoder.encode(receipt)))
        return value
    }

    func request() -> Request {
        let key = idempotencyKey.uuidString.lowercased()
        switch payload {
        case .completion(let bytes):
            return .completion(.init(
                path: .init(taskId: taskID),
                headers: .init(ifMatch: sessionTag, idempotencyKey: key),
                body: .binary(HTTPBody(bytes))
            ))
        case .failure(let failedAt):
            return .failure(.init(
                path: .init(taskId: taskID),
                headers: .init(ifMatch: sessionTag, idempotencyKey: key),
                body: .json(.init(failedAt: failedAt))
            ))
        }
    }

    func matches(_ confirmation: Components.Schemas.TaskSession) -> Bool {
        let assignment = session.assignment
        let window = confirmation.performanceWindow
        guard confirmation.taskId == taskID, UUID(uuidString: confirmation.id) == session.id,
              UUID(uuidString: confirmation.consentId) != nil, confirmation.language == session.language,
              confirmation.startedAt == session.startedAt, window.start == assignment.opensAt,
              window.end.map({ session.startedAt < $0 }) ?? true else { return false }
        // The server can shorten a pinned window to the enrollment end.
        if let cutoff = assignment.cutoffAt, !(window.end.map { $0 <= cutoff } ?? false) {
            return false
        }
        switch payload {
        case .completion(let response):
            return ResponseEvidence(response)?.subject == confirmation.subjectIdentifier
        case .failure(let failedAt):
            return Self.isInWindow(failedAt, session: session, cutoff: window.end)
        }
    }

    func matchingAcknowledgement(_ receipt: Receipt, confirmation: Components.Schemas.TaskSession) throws -> Data? {
        switch (payload, receipt) {
        case let (.completion(response), .completion(accepted)):
            guard let evidence = ResponseEvidence(response),
                  accepted.taskId == taskID, UUID(uuidString: accepted.sessionId) == session.id,
                  UUID(uuidString: accepted.consentId) == UUID(uuidString: confirmation.consentId),
                  accepted.revision == session.assignment.revision, accepted.questionnaireSHA256 == session.assignment.sha256,
                  accepted.language == confirmation.language, accepted.subjectIdentifier == confirmation.subjectIdentifier,
                  accepted.performanceWindow == confirmation.performanceWindow, accepted.responseSHA256 == Self.digest(response),
                  accepted.authored.utf8.elementsEqual(evidence.authored.utf8) else { return nil }
            return try Self.acknowledgement(id: accepted.id, receipt: accepted)
        case let (.failure(failedAt), .failure(accepted)):
            guard accepted.taskId == taskID, UUID(uuidString: accepted.sessionId) == session.id,
                  accepted.failedAt == failedAt, accepted.version > session.assignment.version else { return nil }
            return try Self.acknowledgement(id: accepted.id, receipt: accepted)
        default:
            return nil
        }
    }
}


extension TaskOutcomeCommand {
    /// Read the evidence needed to bind the command and receipt without reserializing FHIR JSON.
    /// The server owns FHIR validation and the precise authored-time and consent checks.
    struct ResponseEvidence {
        let authored: String
        let subject: Components.Schemas.TaskSubjectIdentifier

        init?(_ response: Data) {
            guard let resource = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any],
                  let authored = resource["authored"] as? String,
                  let reference = resource["subject"] as? [String: Any], Set(reference.keys) == ["type", "identifier"],
                  reference["type"] as? String == "Patient",
                  let identifier = reference["identifier"] as? [String: String], Set(identifier.keys) == ["system", "value"],
                  let system = identifier["system"], let value = identifier["value"] else { return nil }
            self.authored = authored
            self.subject = .init(system: system, value: value)
        }
    }
}
