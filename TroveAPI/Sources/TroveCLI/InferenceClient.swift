//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


struct InferenceCredentialReceipt: Encodable, Equatable {
    let connectionId: UUID
    let credentialVersion: UUID
}


extension AuthoringClient {
    private static func matchesCredentialSuffix(_ suffix: String?, credential: String) -> Bool {
        guard credential.utf8.count >= 8 else {
            return suffix == nil
        }
        return suffix?.utf8.elementsEqual(credential.utf8.suffix(4)) == true
    }

    func listInferenceRoutes(group: UUID) async throws -> [Components.Schemas.GroupInferenceRoute] {
        try await request(revision: nil) { client in
            let result = try await client.listGroupInferenceRoutes(.init(path: .init(groupId: group.uuidString)))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            let routes = try result.ok.body.json
            guard routes.allSatisfy({ route in
                guard let grant = route.defaultGrant else {
                    return true
                }
                return UUID(uuidString: grant.groupId) == group
            }) else { throw CLIError.requestFailed }
            return routes
        }
    }

    func createInferenceConnection(
        group: UUID, key: String, input: Components.Schemas.InferenceConnectionCreateInput
    ) async throws -> InferenceCredentialReceipt {
        try await request(revision: nil) { client in
            let result = try await client.createInferenceConnection(.init(
                path: .init(groupId: group.uuidString),
                headers: .init(idempotencyKey: key),
                body: .json(input)
            ))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            let receipt = try result.created.body.json
            let credentialID = UUID(uuidString: input.credential)
            guard let connectionId = UUID(uuidString: receipt.value1.connectionId),
                  connectionId != credentialID,
                  receipt.value1.routeId.utf8.elementsEqual(input.routeId.utf8),
                  receipt.value1.label.utf8.elementsEqual(input.label.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
                  receipt.value1.status == .inactive,
                  let credentialVersion = UUID(uuidString: receipt.value2.credentialVersion),
                  credentialVersion != credentialID,
                  Self.matchesCredentialSuffix(receipt.value1.last4, credential: input.credential) else {
                throw CLIError.requestFailed
            }
            return .init(connectionId: connectionId, credentialVersion: credentialVersion)
        }
    }

    func getInferenceConnection(group: UUID, id: UUID) async throws -> Components.Schemas.InferenceConnectionMetadata {
        try await request(revision: nil) { client in
            let result = try await client.getInferenceConnection(.init(path: .init(groupId: group.uuidString, connectionId: id.uuidString)))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            let metadata = try result.ok.body.json
            guard UUID(uuidString: metadata.connectionId) == id else { throw CLIError.requestFailed }
            if let version = metadata.credentialVersion, UUID(uuidString: version) == nil {
                throw CLIError.requestFailed
            }
            if let approval = metadata.approval, UUID(uuidString: approval.approvalId) == nil {
                throw CLIError.requestFailed
            }
            if let suffix = metadata.last4 {
                guard suffix.utf8.count == 4, suffix.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
                    throw CLIError.requestFailed
                }
            }
            return metadata
        }
    }

    func rotateInferenceCredential(
        group: UUID, id: UUID, key: String, credential: String
    ) async throws -> InferenceCredentialReceipt {
        try await request(revision: nil) { client in
            let result = try await client.rotateInferenceConnectionCredential(.init(
                path: .init(groupId: group.uuidString, connectionId: id.uuidString),
                headers: .init(idempotencyKey: key),
                body: .json(.init(credential: credential))
            ))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            let receipt = try result.ok.body.json
            let credentialID = UUID(uuidString: credential)
            guard UUID(uuidString: receipt.value1.connectionId) == id,
                  id != credentialID,
                  let credentialVersion = UUID(uuidString: receipt.value2.credentialVersion),
                  credentialVersion != credentialID,
                  Self.matchesCredentialSuffix(receipt.value1.last4, credential: credential) else { throw CLIError.requestFailed }
            return .init(connectionId: id, credentialVersion: credentialVersion)
        }
    }

    func disableInferenceConnection(group: UUID, id: UUID) async throws {
        try await request(revision: nil) { client in
            let result = try await client.disableInferenceConnection(.init(path: .init(groupId: group.uuidString, connectionId: id.uuidString)))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            _ = try result.noContent
        }
    }

    func approveInferencePolicy(
        group: UUID, id: UUID, input: Components.Schemas.InferencePolicyApprovalInput
    ) async throws -> Components.Schemas.InferencePolicyApproval {
        try await request(revision: nil) { client in
            let result = try await client.approveInferenceConnectionPolicy(.init(
                path: .init(groupId: group.uuidString, connectionId: id.uuidString),
                body: .json(input)
            ))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            let approval = try result.created.body.json
            guard UUID(uuidString: approval.approvalId) != nil,
                  approval.routeGeneration == input.routeGeneration,
                  approval.routeRevision.utf8.elementsEqual(input.routeRevision.utf8),
                  approval.evidenceSHA256 == input.evidenceSHA256,
                  approval.validUntil == input.validUntil else {
                throw CLIError.requestFailed
            }
            return approval
        }
    }

    func revokeInferenceApproval(group: UUID, id: UUID, approval: UUID) async throws {
        try await request(revision: nil) { client in
            let result = try await client.revokeInferenceConnectionPolicyApproval(.init(
                path: .init(groupId: group.uuidString, connectionId: id.uuidString, approvalId: approval.uuidString)
            ))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            _ = try result.noContent
        }
    }

    func checkInferenceConnection(group: UUID, id: UUID) async throws -> Components.Schemas.InferenceConnectionCheckResult {
        try await request(revision: nil) { client in
            let result = try await client.checkInferenceConnection(.init(path: .init(groupId: group.uuidString, connectionId: id.uuidString)))
            if case let .default(status, _) = result { throw CLIError.httpStatus(status) }
            return try result.ok.body.json
        }
    }
}
