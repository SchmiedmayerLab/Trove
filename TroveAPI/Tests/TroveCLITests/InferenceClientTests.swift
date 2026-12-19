//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import Testing
import TroveAPIClient
@testable import TroveCLI


struct InferenceClientTests {
    private let group = UUID()
    private let id = UUID()
    private let version = UUID()
    private let key = ["dC5F94cE", "9773", "476c", "aC8a", "624Bb6A1f1e1"].joined(separator: "-")
    private let secret = "synthetic!provider:credential"
    private let headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]

    private var collection: String { "/groups/\(group.uuidString)/inference-connections" }
    private var resource: String { "\(collection)/\(id.uuidString)" }

    private var metadata: Components.Schemas.InferenceConnectionMetadata {
        .init(
            connectionId: id.uuidString,
            routeId: "test-route",
            label: "Test",
            status: .inactive,
            credentialVersion: version.uuidString,
            last4: "tial"
        )
    }

    private var receipt: Components.Schemas.InferenceCredentialWriteReceipt {
        .init(value1: metadata, value2: .init(credentialVersion: version.uuidString))
    }

    private func client(_ transport: AuthoringTransport) throws -> AuthoringClient {
        let url = try #require(URL(string: "https://research.example/api/v0"))
        return AuthoringClient(serverURL: url, token: "synthetic-bearer", transport: transport)
    }

    private func assertRequest(
        _ transport: AuthoringTransport, method: HTTPRequest.Method, path: String, idempotencyKey: String? = nil
    ) async throws -> Data {
        let records = await transport.records
        #expect(records.count == 1)
        let record = try #require(records.first)
        let keyHeader = try #require(HTTPField.Name("Idempotency-Key"))
        let delegationHeader = try #require(HTTPField.Name("Trove-Delegation-ID"))
        #expect(record.request.method == method)
        #expect(record.request.path == path)
        #expect(record.request.headerFields[.authorization] == "Bearer synthetic-bearer")
        #expect(record.request.headerFields[delegationHeader] == nil)
        #expect(record.request.headerFields[keyHeader] == idempotencyKey)
        return record.body
    }

    private func wireFields(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try #require(JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any])
    }

    @Test
    func listsOnlyRoutesForTheRequestedGroup() async throws {
        let grant = Components.Schemas.InferenceDefaultGrant(groupId: group.uuidString, defaultRevision: UUID().uuidString, grantSequence: "17")
        var route = Components.Schemas.GroupInferenceRoute(
            routeId: "registered", model: "synthetic", routeGeneration: "1", evidenceSHA256: String(repeating: "a", count: 64), defaultGrant: grant
        )
        let transport = try AuthoringTransport(response: [route], headers: headers)
        #expect(try await client(transport).listInferenceRoutes(group: group) == [route])
        _ = try await assertRequest(transport, method: .get, path: "/groups/\(group.uuidString)/inference-routes")
        route.defaultGrant?.groupId = UUID().uuidString
        let crossGroup = try AuthoringTransport(response: [route], headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(crossGroup).listInferenceRoutes(group: group)
        }
    }

    @Test
    func createsWithExactRetryKeyAndTypedBody() async throws {
        let transport = try AuthoringTransport(response: receipt, status: 201, headers: headers)
        let input = Components.Schemas.InferenceConnectionCreateInput(
            routeId: metadata.routeId,
            defaultGrant: .init(groupId: group.uuidString, defaultRevision: UUID().uuidString, grantSequence: "17"),
            label: "  \(metadata.label) ",
            credential: secret,
            requestedPurpose: .questionnaireAuthoring
        )
        let reply = try await client(transport).createInferenceConnection(group: group, key: key, input: input)
        #expect(reply == InferenceCredentialReceipt(connectionId: id, credentialVersion: version))
        let body = try await assertRequest(transport, method: .post, path: collection, idempotencyKey: key)
        #expect(try JSONDecoder().decode(Components.Schemas.InferenceConnectionCreateInput.self, from: body) == input)
        #expect(!String(decoding: try CLIInput.encode(reply), as: UTF8.self).contains(secret))
    }

    @Test
    func rotatesWithExactRetryKeyAndTypedBody() async throws {
        let transport = try AuthoringTransport(response: receipt, headers: headers)
        let reply = try await client(transport).rotateInferenceCredential(group: group, id: id, key: key, credential: secret)
        #expect(reply == InferenceCredentialReceipt(connectionId: id, credentialVersion: version))
        let body = try await assertRequest(transport, method: .post, path: "\(resource)/rotate-credential", idempotencyKey: key)
        #expect(try JSONDecoder().decode(Components.Schemas.InferenceCredentialRotationInput.self, from: body).credential == secret)
    }

    @Test
    func credentialWriteStdoutOmitsEchoedMetadata() async throws {
        var echoed = metadata
        echoed.routeRevision = secret
        let input = Components.Schemas.InferenceConnectionCreateInput(
            routeId: metadata.routeId, label: metadata.label, credential: secret, requestedPurpose: .questionnaireAuthoring
        )
        let createReceipt = Components.Schemas.InferenceCredentialWriteReceipt(value1: echoed, value2: receipt.value2)
        let create = try AuthoringTransport(response: createReceipt, status: 201, headers: headers)
        let created = try await client(create).createInferenceConnection(group: group, key: key, input: input)

        echoed.label = secret
        echoed.routeId = secret
        let rotateReceipt = Components.Schemas.InferenceCredentialWriteReceipt(value1: echoed, value2: receipt.value2)
        let rotate = try AuthoringTransport(response: rotateReceipt, headers: headers)
        let rotated = try await client(rotate).rotateInferenceCredential(group: group, id: id, key: key, credential: secret)

        for reply in [created, rotated] {
            let output = try CLIInput.encode(reply)
            #expect(!String(decoding: output, as: UTF8.self).contains(secret))
            #expect(try JSONDecoder().decode([String: String].self, from: output) == [
                "connectionId": id.uuidString,
                "credentialVersion": version.uuidString
            ])
        }
    }

    @Test
    func getsConnectionMetadata() async throws {
        let transport = try AuthoringTransport(response: metadata, headers: headers)
        #expect(try await client(transport).getInferenceConnection(group: group, id: id) == metadata)
        #expect(try await assertRequest(transport, method: .get, path: resource).isEmpty)
    }

    @Test
    func rejectsAnotherConnectionsLabel() async throws {
        let transport = try AuthoringTransport(response: receipt, status: 201, headers: headers)
        let input = Components.Schemas.InferenceConnectionCreateInput(
            routeId: metadata.routeId, label: "Other", credential: secret, requestedPurpose: .questionnaireAuthoring
        )
        await #expect(throws: CLIError.requestFailed) {
            try await client(transport).createInferenceConnection(group: group, key: key, input: input)
        }
    }

    @Test
    func refusesFullCredentialInSuffix() async throws {
        var malformed = metadata
        malformed.last4 = secret
        let get = try AuthoringTransport(response: malformed, headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(get).getInferenceConnection(group: group, id: id)
        }
        let rejectedReceipt = Components.Schemas.InferenceCredentialWriteReceipt(value1: malformed, value2: receipt.value2)
        let rotate = try AuthoringTransport(response: rejectedReceipt, headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(rotate).rotateInferenceCredential(group: group, id: id, key: key, credential: secret)
        }
    }

    @Test
    func rejectsMalformedOrMissingCredentialRevision() async throws {
        let input = Components.Schemas.InferenceConnectionCreateInput(
            routeId: metadata.routeId, label: metadata.label, credential: secret, requestedPurpose: .questionnaireAuthoring
        )
        for invalid in [nil, secret] {
            var response = metadata
            response.credentialVersion = invalid
            let transport = try AuthoringTransport(response: response, headers: headers)
            await #expect(throws: CLIError.requestFailed) {
                try await client(transport).rotateInferenceCredential(group: group, id: id, key: key, credential: secret)
            }
            let create = try AuthoringTransport(response: response, status: 201, headers: headers)
            await #expect(throws: CLIError.requestFailed) {
                try await client(create).createInferenceConnection(group: group, key: key, input: input)
            }
        }
    }

    @Test
    func approvesExactReviewedPolicy() async throws {
        let expiry = Date(timeIntervalSince1970: 3_200_000_000)
        let digest = String(repeating: "a", count: 64)
        let principal = Components.Schemas.InferenceApprovalPrincipal(issuer: "https://issuer.example", subject: "e\u{301}")
        let input = Components.Schemas.InferencePolicyApprovalInput(
            routeGeneration: "9007199254740993", routeRevision: "reviewed", evidenceSHA256: digest, validUntil: expiry, allowedPrincipals: [principal]
        )
        let approval = Components.Schemas.InferencePolicyApproval(
            approvalId: UUID().uuidString,
            purpose: .questionnaireAuthoring,
            routeGeneration: input.routeGeneration,
            routeRevision: input.routeRevision,
            evidenceSHA256: digest,
            validFrom: expiry.addingTimeInterval(-60),
            validUntil: expiry
        )
        let transport = try AuthoringTransport(response: approval, status: 201, headers: headers)
        #expect(try await client(transport).approveInferencePolicy(group: group, id: id, input: input) == approval)
        let body = try await assertRequest(transport, method: .post, path: "\(resource)/policy-approvals")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try TroveDateTranscoder().decode(decoder.singleValueContainer().decode(String.self))
        }
        let sent = try decoder.decode(Components.Schemas.InferencePolicyApprovalInput.self, from: body)
        #expect(sent == input)
        let sentPrincipal = try #require(sent.allowedPrincipals.first)
        #expect(sentPrincipal.subject.utf8.elementsEqual(principal.subject.utf8))

        try await assertApprovalIdentifiers(approval, input: input)
    }

    private func assertApprovalIdentifiers(
        _ approval: Components.Schemas.InferencePolicyApproval, input: Components.Schemas.InferencePolicyApprovalInput
    ) async throws {
        var validMetadata = metadata
        validMetadata.approval = approval
        let valid = try AuthoringTransport(response: validMetadata, headers: headers)
        #expect(try await client(valid).getInferenceConnection(group: group, id: id).approval?.approvalId == approval.approvalId)

        for invalid in [nil, "invalid"] {
            var approvalFields = try wireFields(approval)
            approvalFields["approvalId"] = invalid
            let body = try JSONSerialization.data(withJSONObject: approvalFields)
            let approve = AuthoringTransport(responseBytes: body, status: 201, headers: headers)
            await #expect(throws: CLIError.requestFailed) {
                try await client(approve).approveInferencePolicy(group: group, id: id, input: input)
            }
            var metadataFields = try wireFields(metadata)
            metadataFields["approval"] = approvalFields
            let lookup = try AuthoringTransport(responseBytes: JSONSerialization.data(withJSONObject: metadataFields), headers: headers)
            await #expect(throws: CLIError.requestFailed) {
                try await client(lookup).getInferenceConnection(group: group, id: id)
            }
        }
    }

    @Test
    func disablesConnectionWithoutABody() async throws {
        let transport = try AuthoringTransport(response: "", status: 204, headers: [.cacheControl: "no-store"])
        try await client(transport).disableInferenceConnection(group: group, id: id)
        #expect(try await assertRequest(transport, method: .post, path: "\(resource)/disable").isEmpty)
    }

    @Test
    func revokesNamedApprovalWithoutABody() async throws {
        let approval = UUID()
        let transport = try AuthoringTransport(response: "", status: 204, headers: [.cacheControl: "no-store"])
        try await client(transport).revokeInferenceApproval(group: group, id: id, approval: approval)
        let path = "\(resource)/policy-approvals/\(approval.uuidString)/revoke"
        #expect(try await assertRequest(transport, method: .post, path: path).isEmpty)
    }

    @Test
    func checksConnectionWithoutABodyAndReturnsOutcome() async throws {
        let outcome = Components.Schemas.InferenceConnectionCheckResult(outcome: .failed)
        let transport = try AuthoringTransport(response: outcome, headers: headers)
        #expect(try await client(transport).checkInferenceConnection(group: group, id: id) == outcome)
        #expect(try await assertRequest(transport, method: .post, path: "\(resource)/check").isEmpty)
    }

    @Test
    func rejectsMetadataForAnotherConnection() async throws {
        let transport = try AuthoringTransport(response: metadata, headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(transport).getInferenceConnection(group: group, id: UUID())
        }
    }

    @Test
    func reportsOnlyStatusFromProblemResponse() async throws {
        let transport = try AuthoringTransport(
            response: Components.Schemas.ProblemDetails(title: secret, status: 400, detail: secret),
            status: 409,
            headers: [.contentType: "application/problem+json", .cacheControl: "no-store"]
        )
        await #expect(throws: CLIError.httpStatus(409)) {
            try await client(transport).rotateInferenceCredential(group: group, id: id, key: key, credential: secret)
        }
        #expect(await transport.records.count == 1)
    }
}


extension InferenceClientTests {
    @Test(arguments: [true, false])
    func rejectsCredentialEchoInEitherReceiptID(echoInConnectionID: Bool) async throws {
        let credential = UUID().uuidString.lowercased()
        var response = metadata
        response.last4 = String(credential.suffix(4))
        if echoInConnectionID {
            response.connectionId = credential.uppercased()
        } else {
            response.credentialVersion = credential.uppercased()
        }
        let input = Components.Schemas.InferenceConnectionCreateInput(
            routeId: response.routeId, label: response.label, credential: credential, requestedPurpose: .questionnaireAuthoring
        )
        let create = try AuthoringTransport(response: response, status: 201, headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(create).createInferenceConnection(group: group, key: key, input: input)
        }

        let target = try #require(UUID(uuidString: response.connectionId))
        let rotate = try AuthoringTransport(response: response, headers: headers)
        await #expect(throws: CLIError.requestFailed) {
            try await client(rotate).rotateInferenceCredential(group: group, id: target, key: key, credential: credential)
        }
    }
}
