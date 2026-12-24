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
import TroveAPIClient


private struct AuthoringAuthorization: ClientMiddleware {
    private static let maximumProblemBytes = 1024 * 1024
    private static let maximumExportMetadataBytes = 8 * 1024 * 1024
    // Match StudyExportLimits.maximumPageBytes to accommodate pages from any server configuration.
    private static let maximumExportPageBytes = 96 * 1024 * 1024

    let token: String
    /// The exact strong entity tag the request must carry, or nil when it carries none.
    let expectedTag: String?

    private static func exportJSONLimit(for operationID: String) -> Int? {
        switch operationID {
        case Operations.CreateStudyExport.id, Operations.ExecuteStudyExport.id, Operations.GetStudyExport.id:
            maximumExportMetadataBytes
        case Operations.GetStudyExportPage.id:
            maximumExportPageBytes
        default:
            nil
        }
    }

    /// Keeps the server's typed findings, which name the elements to correct. Other response text stays unprinted.
    private static func refusal(_ status: Int, body: HTTPBody?) async -> CLIError {
        guard (400..<500).contains(status), let body,
              let data = try? await Data(collecting: body, upTo: maximumProblemBytes),
              let problem = try? JSONDecoder().decode(Components.Schemas.ProblemDetails.self, from: data),
              let diagnostics = problem.diagnostics, !diagnostics.isEmpty else {
            return .httpStatus(status)
        }
        return .refused(status, diagnostics)
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var authenticated = request
        if let expectedTag {
            guard authenticated.headerFields[.ifMatch] != nil else {
                throw CLIError.requestFailed
            }
            // The runtime URI-escapes generated header strings. Supply the actual strong
            // entity tag from its typed source rather than decoding arbitrary header text.
            authenticated.headerFields[.ifMatch] = expectedTag
        } else if authenticated.headerFields[.ifMatch] != nil {
            throw CLIError.requestFailed
        }
        authenticated.headerFields[.authorization] = "Bearer \(token)"
        let verifiedDownload = operationID == Operations.GetStudyRecording.id || operationID == Operations.DownloadStudyExport.id
        if verifiedDownload {
            authenticated.headerFields[.acceptEncoding] = "identity"
        }
        let (response, responseBody) = try await next(authenticated, body, baseURL)
        let limit = Self.exportJSONLimit(for: operationID)
        let status = response.status.code
        let requiresOK = operationID == Operations.DownloadStudyExport.id || limit != nil
        // Reject undocumented export statuses before collecting or decoding the body.
        guard (200..<300).contains(status), !requiresOK || status == 200 else {
            throw await Self.refusal(status, body: responseBody)
        }
        if verifiedDownload, let encoding = response.headerFields[.contentEncoding],
           encoding.trimmingCharacters(in: .whitespaces).lowercased() != "identity" {
            throw CLIError.requestFailed
        }
        if let limit, let responseBody {
            let metadata = try await HTTPBody.ByteChunk(collecting: responseBody, upTo: limit)
            if operationID != Operations.GetStudyExportPage.id {
                // The generated decoder can round a raw boundary before the typed scope is compared.
                try ExportScopeTimestamp.validateReceipt(Data(metadata))
            }
            return (response, HTTPBody(metadata))
        }
        return (response, responseBody)
    }
}


struct AuthoringClient: Sendable {
    private let serverURL: URL
    private let tokenProvider: @Sendable () async throws -> String
    private let transport: any ClientTransport

    init(serverURL: URL, token: String, transport: any ClientTransport) {
        self.init(serverURL: serverURL, tokenProvider: { token }, transport: transport)
    }

    init(serverURL: URL, tokenProvider: @escaping @Sendable () async throws -> String, transport: any ClientTransport) {
        self.serverURL = serverURL
        self.tokenProvider = tokenProvider
        self.transport = transport
    }

    func createStudy(group: UUID, input: Components.Schemas.StudyCreateInput) async throws -> Components.Schemas.StudyResponse {
        try await request(revision: nil) { client in
            try await client.postGroupsGroupIdStudies(.init(path: .init(groupId: group.uuidString), body: .json(input))).created.body.json
        }
    }

    func getStudy(_ study: UUID, delegation: UUID?) async throws -> Components.Schemas.StudyResponse {
        try await request(revision: nil) { client in
            try await client.getStudiesStudyId(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
        }
    }

    func editStudy(
        _ study: UUID,
        revision: UUID,
        delegation: UUID?,
        input: Components.Schemas.StudyPatchInput
    ) async throws -> Components.Schemas.StudyResponse {
        try await request(revision: revision) { client in
            try await client.patchStudiesStudyId(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString, ifMatch: CLIInput.revisionHeader(revision)),
                body: .json(input)
            )).ok.body.json
        }
    }

    func importQuestionnaire(
        _ study: UUID,
        revision: UUID,
        delegation: UUID?,
        input: Components.Schemas.QuestionnaireComponentInput,
        component: UUID? = nil
    ) async throws -> Components.Schemas.QuestionnaireComponentResponse {
        let requestInput: Components.Schemas.QuestionnaireComponentInput
        if let component, input.administrationLanguages == nil {
            let existing = try await getQuestionnaire(study, component: component, delegation: delegation)
            requestInput = .init(name: input.name, data: input.data, administrationLanguages: existing.administrationLanguages)
        } else {
            requestInput = input
        }
        return try await request(revision: revision) { client in
            if let component {
                return try await client.putStudiesStudyIdComponentsQuestionnaireComponentId(.init(
                    path: .init(studyId: study.uuidString, componentId: component.uuidString),
                    headers: .init(troveDelegationID: delegation?.uuidString, ifMatch: CLIInput.revisionHeader(revision)),
                    body: .json(requestInput)
                )).ok.body.json
            }
            return try await client.postStudiesStudyIdComponentsQuestionnaire(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString, ifMatch: CLIInput.revisionHeader(revision)),
                body: .json(requestInput)
            )).created.body.json
        }
    }

    func getQuestionnaire(
        _ study: UUID,
        component: UUID,
        delegation: UUID?
    ) async throws -> Components.Schemas.QuestionnaireComponentResponse {
        try await request(revision: nil) { client in
            let response = try await client.getStudiesStudyIdComponentsQuestionnaireComponentId(.init(
                path: .init(studyId: study.uuidString, componentId: component.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
            guard UUID(uuidString: response.id) == component else {
                throw CLIError.requestFailed
            }
            return response
        }
    }

    func validateStudy(_ study: UUID, revision: UUID, delegation: UUID?) async throws -> Components.Schemas.StudyDraftValidation {
        try await request(revision: revision) { client in
            let output = try await client.validateStudyDraft(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(ifMatch: CLIInput.revisionHeader(revision), troveDelegationID: delegation?.uuidString)
            ))
            let report = switch output {
            case .created(let created): try created.body.json
            case .ok(let ok): try ok.body.json
            default: throw CLIError.requestFailed
            }
            // A candidate exists exactly for a valid result of the reviewed revision.
            guard UUID(uuidString: report.draftRevision) == revision,
                  (report.status == .valid) == (report.candidate != nil),
                  (report.status == .valid) == (output.createdIfPresent != nil) else {
                throw CLIError.requestFailed
            }
            return report
        }
    }

    func validateQuestionnaire(_ study: UUID, component: UUID, delegation: UUID?) async throws -> Components.Schemas.QuestionnaireValidation {
        try await request(revision: nil) { client in
            let result = try await client.validateStudyComponent(.init(
                path: .init(studyId: study.uuidString, componentId: component.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString)
            )).ok.body.json
            guard UUID(uuidString: result.componentId) == component else {
                throw CLIError.requestFailed
            }
            return result
        }
    }

    func evaluateScenarios(
        _ study: UUID,
        component: UUID,
        delegation: UUID?,
        input: Components.Schemas.QuestionnaireScenarioInput
    ) async throws -> Components.Schemas.QuestionnaireScenarioReport {
        try await request(revision: nil) { client in
            let report = try await client.evaluateQuestionnaireScenarios(.init(
                path: .init(studyId: study.uuidString, componentId: component.uuidString),
                headers: .init(troveDelegationID: delegation?.uuidString),
                body: .json(input)
            )).ok.body.json
            // One result per requested scenario, in request order.
            guard UUID(uuidString: report.componentId) == component,
                  report.scenarios.map(\.name) == input.scenarios.map(\.name) else {
                throw CLIError.requestFailed
            }
            return report
        }
    }

    func publishStudy(_ study: UUID, revision: UUID, validation: UUID) async throws -> Components.Schemas.PublishedStudyResponse {
        try await request(revision: revision) { client in
            let publication = try await client.postStudiesStudyIdPublish(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(ifMatch: CLIInput.revisionHeader(revision)),
                body: .json(.init(validationId: validation.uuidString))
            )).created.body.json
            guard UUID(uuidString: publication.id) == validation, UUID(uuidString: publication.studyId) == study else {
                throw CLIError.requestFailed
            }
            return publication
        }
    }

    func getStudyAudit(_ study: UUID, limit: Int, before: UUID?) async throws -> Components.Schemas.StudyAuditPage {
        guard (1...100).contains(limit) else {
            throw CLIError.invalidInput
        }
        return try await request(revision: nil) { client in
            let page = try await client.getStudiesStudyIdAuditEvents(.init(
                path: .init(studyId: study.uuidString),
                query: .init(limit: limit, before: before?.uuidString)
            )).ok.body.json
            guard UUID(uuidString: page.studyId) == study, page.records.count <= limit else {
                throw CLIError.requestFailed
            }
            return page
        }
    }

    func getStudyTasks(_ study: UUID, after: String?, limit: Int) async throws -> Components.Schemas.StudyTaskPage {
        guard (1...100).contains(limit) else { throw CLIError.invalidInput }
        return try await request(revision: nil) { client in
            let page = try await client.getStudyTasks(.init(
                path: .init(studyId: study.uuidString), query: .init(after: after, limit: limit)
            )).ok.body.json
            guard UUID(uuidString: page.studyId) == study, page.items.count <= limit else { throw CLIError.requestFailed }
            return page
        }
    }

    func getStudyData(
        _ study: UUID,
        versions: Components.Schemas.StudyDataVersions,
        limit: Int,
        before: UUID?
    ) async throws -> Components.Schemas.StudyDataPage {
        guard (1...100).contains(limit) else {
            throw CLIError.invalidInput
        }
        return try await request(revision: nil) { client in
            let page = try await client.getStudyData(.init(
                path: .init(studyId: study.uuidString),
                query: .init(limit: limit, before: before?.uuidString, versions: versions)
            )).ok.body.json
            guard UUID(uuidString: page.studyId) == study, page.versions == versions,
                  page.records.count <= limit,
                  page.records.allSatisfy({ (1...512).contains($0.outputs.count) }),
                  page.records.reduce(0, { $0 + $1.outputs.count }) <= 1024 else {
                throw CLIError.requestFailed
            }
            return page
        }
    }

    func getStudyOmissions(_ study: UUID, limit: Int, before: UUID?) async throws -> Components.Schemas.StudyOmissionPage {
        guard (1...100).contains(limit) else {
            throw CLIError.invalidInput
        }
        return try await request(revision: nil) { client in
            let page = try await client.getStudyOmissions(.init(
                path: .init(studyId: study.uuidString),
                query: .init(limit: limit, before: before?.uuidString)
            )).ok.body.json
            guard UUID(uuidString: page.studyId) == study, page.omissions.count <= limit, page.total >= page.omissions.count else {
                throw CLIError.requestFailed
            }
            return page
        }
    }

    func getStudyRecording(
        _ study: UUID,
        grant: UUID,
        versions: Components.Schemas.StudyDataVersions
    ) async throws -> HTTPBody {
        try await request(revision: nil) { client in
            let response = try await client.getStudyRecording(.init(
                path: .init(studyId: study.uuidString, grantId: grant.uuidString),
                query: .init(versions: versions)
            )).ok
            guard Self.isRecordingMediaType(response.headers.xRecordingContentType) else { throw CLIError.requestFailed }
            return try response.body.binary
        }
    }

    func request<Value>(revision: UUID?, operation: (Client) async throws -> Value) async throws -> Value {
        try await request(tag: revision.map(CLIInput.revisionHeader), operation: operation)
    }

    func request<Value>(tag: String?, operation: (Client) async throws -> Value) async throws -> Value {
        do {
            let token = try await tokenProvider()
            let client = Client(
                serverURL: serverURL,
                configuration: .trove,
                transport: transport,
                middlewares: [AuthoringAuthorization(token: token, expectedTag: tag)]
            )
            return try await operation(client)
        } catch {
            // Generated ClientError can retain request headers and response bodies; never print it.
            throw CLIError.preservingCancellation(error)
        }
    }
}


extension AuthoringClient {
    func createDelegation(
        _ study: UUID, input: Components.Schemas.StudyDelegationInput
    ) async throws -> Components.Schemas.StudyDelegation {
        try await request(revision: nil) { client in
            let grant = try await client.createStudyDelegation(.init(
                path: .init(studyId: study.uuidString), body: .json(input)
            )).created.body.json
            guard UUID(uuidString: grant.studyId) == study, grant.clientId == input.clientId, grant.preset == input.preset,
                  grant.revokedAt == nil else {
                throw CLIError.requestFailed
            }
            return grant
        }
    }

    func listDelegations(_ study: UUID, limit: Int, before: UUID?) async throws -> Components.Schemas.StudyDelegationPage {
        guard (1...100).contains(limit) else {
            throw CLIError.invalidInput
        }
        return try await request(revision: nil) { client in
            let page = try await client.listStudyDelegations(.init(
                path: .init(studyId: study.uuidString), query: .init(before: before?.uuidString, limit: limit)
            )).ok.body.json
            guard page.items.count <= limit, page.items.allSatisfy({ UUID(uuidString: $0.studyId) == study }) else {
                throw CLIError.requestFailed
            }
            return page
        }
    }

    func revokeDelegation(_ study: UUID, delegation: UUID) async throws -> Components.Schemas.StudyDelegation {
        try await request(revision: nil) { client in
            let grant = try await client.revokeStudyDelegation(.init(
                path: .init(studyId: study.uuidString, delegationId: delegation.uuidString)
            )).ok.body.json
            guard UUID(uuidString: grant.id) == delegation, UUID(uuidString: grant.studyId) == study, grant.revokedAt != nil else {
                throw CLIError.requestFailed
            }
            return grant
        }
    }
}


extension Operations.ValidateStudyDraft.Output {
    fileprivate var createdIfPresent: Operations.ValidateStudyDraft.Output.Created? {
        if case .created(let created) = self { created } else { nil }
    }
}


extension AuthoringClient {
    /// A media type of a registered recording format, or one a clinical record attachment's source declared, which the
    /// registry's `source-file` pattern admits.
    static func isRecordingMediaType(_ value: String) -> Bool {
        let registered = [
            "text/csv", "application/json", "application/octet-stream", "application/fhir+json",
            "application/fhir+json; fhirVersion=1.0", "application/fhir+json; fhirVersion=4.0", "application/hl7-cda+xml"
        ]
        let token = "[a-z0-9][a-z0-9!#$&^_.+-]{0,126}"
        let pattern = "^\(token)/\(token)(; \(token)=([^\\s\";]+|\"[^\"]*\"))*$"
        return registered.contains(value) || value.utf8.count <= 256 && value.utf8.allSatisfy { (0x20...0x7e).contains($0) }
            && value.range(of: pattern, options: .regularExpression) != nil
    }
}
