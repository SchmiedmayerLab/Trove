//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import AsyncHTTPClient
import Crypto
import Foundation
import TroveAPIServer
import TroveAPITypes
import Vapor


/// A private, pinned validation service validates the complete IG before local model decoding.
/// Neither its address nor its expected identity may come from a participant request.
struct FHIRValidationClient: Sendable {
    enum Purpose: String, Codable, Sendable {
        case event
        case questionnaire
        case questionnaireResponse = "questionnaire-response"
        case questionnaireResponseStructure = "questionnaire-response-structure"
        case taskObservationExchange = "task-observation-exchange"

        var route: String {
            switch self {
            case .event: ""
            case .questionnaire: "/questionnaire"
            case .questionnaireResponse: "/questionnaire-response"
            case .questionnaireResponseStructure: "/questionnaire-response-structure"
            case .taskObservationExchange: "/task-observation-exchange"
            }
        }
    }

    struct Reply: Decodable, Sendable {
        let valid: Bool
        let sha256: String
        let contractRevision: String
        let validatorIdentity: String
        let code: String?
        let purpose: Purpose?
    }

    /// The validator's findings for authoring content: one questionnaire, or one questionnaire and response pair.
    struct AuthoringResult: Sendable {
        let status: ValidationStatus
        let diagnostics: [ValidationDiagnostic]
        /// The configured identity, when one is configured, whatever the status.
        let validatorIdentity: String?
    }

    private struct AuthoringBodyReadFailure: Error {
        let status: Int
    }

    private struct AuthoringReply: Decodable {
        let status: ValidationStatus
        let sha256: String
        let contractRevision: String
        let validatorIdentity: String
        let purpose: Purpose
        let diagnostics: [ValidationDiagnostic]
        let omittedDiagnostics: Int?
    }

    static let contractVersion = CollectionContract.version
    static let contractRevision = CollectionContract.revision
    static let maximumBytes = EventSubmissionLimits.maximumEventBytes
    /// Matches the worker's `MAX_REPLY` and `MAX_DIAGNOSTICS`.
    static let maximumAuthoringReplyBytes = 256 * 1024
    static let maximumWorkerDiagnostics = 100
    static let unavailable = ServerError(status: .serviceUnavailable, title: "Validation Unavailable", detail: "Try again later")
    static let invalid = ServerError(status: .unprocessableContent, title: "Invalid Event", detail: "Invalid or unsupported Grove FHIR event")
    static let tooLarge = ServerError(status: .contentTooLarge, title: "Event Too Large", detail: "Event exceeds the admission size limit")

    let expectedIdentity: String?
    let nativeEventQualification: NativeEventQualificationInput?
    private let authoringLogger: Logger?
    private let send: @Sendable (Purpose, Data) async throws -> (Int, Data)

    init(
        application: Application,
        endpoint: String? = Environment.get("FHIR_VALIDATOR_URL"),
        identity: String? = Environment.get("FHIR_VALIDATOR_IDENTITY")
    ) throws {
        self.nativeEventQualification = NativeEventQualificationInput(
            base64: Environment.get("FHIR_VALIDATION_NATIVE_QUALIFICATION_BASE64"),
            approvedIdentity: Environment.get("FHIR_VALIDATION_NATIVE_QUALIFICATION_IDENTITY")
        )
        let transport = try application.outboundTransport
        if let endpoint {
            guard try transport.validateEndpoint(endpoint).path == "/validate" else {
                throw OutboundTransportConfiguration.Failure.invalidEndpoint
            }
        }
        self.expectedIdentity = identity
        self.authoringLogger = application.logger
        let client = application.http.client.shared
        self.send = { purpose, bytes in
            guard let endpoint else { throw Self.unavailable }
            var request = HTTPClientRequest(url: endpoint + purpose.route)
            request.method = .POST
            request.headers = ["Content-Type": "application/fhir+json"]
            request.body = .bytes(ByteBuffer(data: bytes))
            let response = try await client.execute(request, timeout: .seconds(130))
            let limit = [.event, .questionnaireResponseStructure, .taskObservationExchange].contains(purpose)
                ? 2048 : Self.maximumAuthoringReplyBytes
            let status = Int(response.status.code)
            do {
                return (status, Data(try await response.body.collect(upTo: limit).readableBytesView))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if purpose == .questionnaire || purpose == .questionnaireResponse {
                    throw AuthoringBodyReadFailure(status: status)
                }
                throw error
            }
        }
    }

    /// Injectable transport for boundary tests; production uses the application-owned HTTP client.
    init(expectedIdentity: String?, send: @escaping @Sendable (Data) async throws -> (Int, Data)) {
        self.expectedIdentity = expectedIdentity
        self.nativeEventQualification = nil
        self.authoringLogger = nil
        self.send = { purpose, bytes in
            guard purpose == .event else { throw Self.unavailable }
            return try await send(bytes)
        }
    }

    init(expectedIdentity: String?, sendForPurpose: @escaping @Sendable (Purpose, Data) async throws -> (Int, Data)) {
        self.expectedIdentity = expectedIdentity
        self.nativeEventQualification = nil
        self.authoringLogger = nil
        self.send = sendForPurpose
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func frame(questionnaire: Data, resource: Data) -> Data? {
        guard questionnaire.count + resource.count <= maximumBytes,
              [questionnaire, resource].allSatisfy({ (try? JSONSerialization.jsonObject(with: $0)) is [String: Any] }) else {
            return nil
        }
        var bundle = Data(#"{"resourceType":"Bundle","type":"collection","entry":[{"resource":"#.utf8)
        bundle.append(questionnaire)
        bundle.append(Data(#"},{"resource":"#.utf8))
        bundle.append(resource)
        bundle.append(Data("}]}".utf8))
        return bundle
    }

    func validate(_ bytes: Data) async throws -> String {
        try await validateAdmission(bytes, purpose: .event)
    }

    /// Checks one participant QuestionnaireResponse with the reusable engine, without its Questionnaire.
    ///
    /// The engine checks the response's own structure and profile. Whether it answers the Questionnaire is decided
    /// separately against the exact published bytes.
    func validateResponseStructure(_ bytes: Data) async throws -> String {
        try await validateAdmission(bytes, purpose: .questionnaireResponseStructure)
    }

    /// The receipt's published Questionnaire supplies context for the emitted exchange's embedded response.
    func validateTaskObservationExchange(questionnaire: Data, exchange: Data) async throws -> String {
        guard let bundle = Self.frame(questionnaire: questionnaire, resource: exchange) else {
            throw Self.invalid
        }
        return try await validateAdmission(bundle, purpose: .taskObservationExchange)
    }

    private func validateAdmission(_ bytes: Data, purpose: Purpose) async throws -> String {
        guard bytes.count <= Self.maximumBytes else { throw Self.tooLarge }
        guard !bytes.isEmpty else { throw Self.invalid }
        let expectedIdentity = try requireIdentity()
        let (status, data) = try await exchange(bytes, purpose: purpose)
        guard data.count <= 2048, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.sha256 == Self.digest(bytes),
              reply.contractRevision == Self.contractRevision, reply.validatorIdentity == expectedIdentity,
              reply.purpose == (purpose == .event ? nil : purpose) else {
            throw Self.unavailable
        }
        if status == 422 && !reply.valid && ["invalid_json", "invalid_fhir"].contains(reply.code) {
            throw Self.invalid
        }
        guard status == 200, reply.valid, reply.code == nil else { throw Self.unavailable }
        return expectedIdentity
    }

    /// Validates one Questionnaire's exact bytes. Only `valid` establishes validity.
    func validateQuestionnaire(_ bytes: Data) async throws -> AuthoringResult {
        try await validateAuthoring(bytes, purpose: .questionnaire)
    }

    /// Validates a response against its exact Questionnaire with the official validator.
    ///
    /// The worker receives one collection Bundle that embeds both documents byte for byte, so the response's canonical
    /// resolves only to these Questionnaire bytes. Each document must be exactly one JSON object on its own; otherwise
    /// one document could close the framing and supply the other.
    func validateQuestionnaireResponse(questionnaire: Data, response: Data) async throws -> AuthoringResult {
        guard let bundle = Self.frame(questionnaire: questionnaire, resource: response) else {
            let finding = ValidationDiagnostic.trove(
                "pair-input",
                path: "",
                message: "The Questionnaire and the QuestionnaireResponse must each be one JSON object, together within the size limit."
            )
            return .init(status: .invalid, diagnostics: [finding], validatorIdentity: expectedIdentity)
        }
        return try await validateAuthoring(bundle, purpose: .questionnaireResponse)
    }

    func requireIdentity() throws -> String {
        guard let expectedIdentity, expectedIdentity.hasPrefix("sha256:"),
              expectedIdentity.dropFirst(7).count == 64,
              expectedIdentity.dropFirst(7).allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw Self.unavailable
        }
        return expectedIdentity
    }

    private func exchange(_ bytes: Data, purpose: Purpose) async throws -> (Int, Data) {
        do {
            let result = try await send(purpose, bytes)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Transport errors can contain addresses or remote response data. Do not surface them.
            throw Self.unavailable
        }
    }
}


extension FHIRValidationClient {
    private static func authoringTransportFailure(_ error: any Error) -> String {
        guard let transport = error as? HTTPClientError else {
            return "transport-failed"
        }
        return switch transport {
        case .deadlineExceeded: "request-deadline"
        case .connectTimeout: "connect-timeout"
        case .readTimeout: "read-timeout"
        default: "transport-failed"
        }
    }

    private func validateAuthoring(_ bytes: Data, purpose: Purpose) async throws -> AuthoringResult {
        let limit = purpose == .questionnaire ? EventSubmissionLimits.Configuration.standard.recordBytes : Self.maximumBytes
        guard !bytes.isEmpty, bytes.count <= limit else {
            let finding = ValidationDiagnostic.trove(
                "size-limit", path: "", message: "The resource is empty or larger than the \(limit / 1024 / 1024) MiB validation limit."
            )
            return .init(status: .invalid, diagnostics: [finding], validatorIdentity: expectedIdentity)
        }
        let unavailable = AuthoringResult(status: .unavailable, diagnostics: [], validatorIdentity: expectedIdentity)
        let started = ContinuousClock.now
        guard let expectedIdentity = try? requireIdentity() else {
            logAuthoringExchange(purpose, classification: "identity-unavailable", status: nil, started: started)
            return unavailable
        }
        guard let (status, data) = try await exchangeForAuthoring(bytes, purpose: purpose, started: started) else {
            return unavailable
        }
        var classification = "reply-bounds"
        defer {
            logAuthoringExchange(purpose, classification: classification, status: status, started: started)
        }
        // Only a reply bound to these bytes, pins and purpose, with findings consistent with its status, is a result.
        guard let reply = checkedAuthoringReply(
            data, bytes: bytes, identity: expectedIdentity, purpose: purpose, classification: &classification
        ) else {
            return unavailable
        }
        let hasErrors = reply.diagnostics.contains { $0.severity == .error }
        switch (status, reply.status) {
        case (200, .valid) where !hasErrors, (422, .invalid) where hasErrors, (422, .incomplete) where !hasErrors:
            classification = reply.status.rawValue
            var diagnostics = reply.diagnostics
            if let omitted = reply.omittedDiagnostics, omitted > 0 {
                diagnostics.append(.trove(
                    "diagnostics-omitted", path: "", message: "\(omitted) further findings are not shown.", severity: .information
                ))
            }
            return .init(status: reply.status, diagnostics: diagnostics, validatorIdentity: expectedIdentity)
        case (503, .unavailable):
            classification = "worker-unavailable"
            return unavailable
        default:
            classification = "reply-status-mismatch"
            return unavailable
        }
    }

    private func checkedAuthoringReply(
        _ data: Data, bytes: Data, identity: String, purpose: Purpose, classification: inout String
    ) -> AuthoringReply? {
        guard data.count <= Self.maximumAuthoringReplyBytes else {
            return nil
        }
        classification = "reply-shape"
        guard let reply = try? JSONDecoder().decode(AuthoringReply.self, from: data) else {
            return nil
        }
        classification = "reply-binding"
        guard reply.sha256 == Self.digest(bytes), reply.contractRevision == Self.contractRevision,
              reply.validatorIdentity == identity, reply.purpose == purpose else {
            return nil
        }
        classification = "reply-bounds"
        guard reply.diagnostics.count <= Self.maximumWorkerDiagnostics, (reply.omittedDiagnostics ?? 1) > 0 else {
            return nil
        }
        return reply
    }

    private func logAuthoringExchange(_ purpose: Purpose, classification: String, status: Int?, started: ContinuousClock.Instant) {
        guard let authoringLogger else {
            return
        }
        let elapsed = started.duration(to: .now).components
        let milliseconds = min(3_600_000, elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let httpStatus = status.flatMap { (100...599).contains($0) ? String($0) : nil }
        authoringLogger.info("Authoring validator exchange", metadata: [
            "purpose": .string(purpose.rawValue),
            "outcome": .string(classification),
            "elapsed_ms": .string(String(milliseconds)),
            "http_status": .string(httpStatus ?? "none")
        ])
    }

    private func exchangeForAuthoring(_ bytes: Data, purpose: Purpose, started: ContinuousClock.Instant) async throws -> (Int, Data)? {
        do {
            let result = try await send(purpose, bytes)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            logAuthoringExchange(purpose, classification: "cancelled", status: nil, started: started)
            throw CancellationError()
        } catch let failure as AuthoringBodyReadFailure {
            logAuthoringExchange(purpose, classification: "response-body-unavailable", status: failure.status, started: started)
            return nil
        } catch {
            logAuthoringExchange(purpose, classification: Self.authoringTransportFailure(error), status: nil, started: started)
            return nil
        }
    }
}
