// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Persisted, actor-scoped idempotency for credential writes. Callers authorize and lock their target first.
struct InferenceCredentialCommandStore: Sendable {
    enum Failure: Error, Equatable {
        case keyReused
        case unavailable
    }

    enum Operation: String, Sendable {
        case create
        case rotate
    }

    struct Scope: Sendable {
        let groupID: UUID
        let targetID: UUID
        let operation: Operation
        let actor: AuditActor
        let requestID: UUID

        func binding(
            routeID: String, label: String?, defaultGrant: InferenceConnectionService.DefaultGrant?
        ) throws -> Data {
            var fields = [
                groupID.uuidString.lowercased(), targetID.uuidString.lowercased(), operation.rawValue,
                actor.issuer, actor.subject, requestID.uuidString.lowercased(), routeID, label ?? ""
            ]
            if let defaultGrant {
                fields.append(defaultGrant.revision.uuidString.lowercased())
                fields.append(String(defaultGrant.sequence))
            }
            return try InferenceCredentialCommandStore.binding(Data(), appending: fields)
        }
    }

    struct Command: Sendable {
        let id: UUID
        let connectionID: UUID
        let revisionID: UUID
        let selectionID: UUID?
        let receipt: InferenceConnectionService.Metadata?
    }

    private struct Row: Decodable {
        enum CodingKeys: String, CodingKey {
            case id, receipt
            case connectionID = "connection_id"
            case revisionID = "revision_id"
            case selectionID = "credential_selection_audit_id"
            case keyID = "key_id"
            case code = "credential_mac"
        }

        let id: UUID
        let connectionID: UUID
        let revisionID: UUID
        let selectionID: UUID?
        let keyID: String
        let code: Data
        let receipt: String?
    }

    enum PendingLookup: Sendable {
        case skip
        case verify(route: InferenceConnectionService.Route?)
    }

    private static let tagLength = 32

    let authentication: CredentialEncryption

    private static func binding(_ prefix: Data, appending fields: [String]) throws -> Data {
        var data = prefix
        for field in fields {
            guard field.utf8.count <= 4096 else { throw Failure.unavailable }
            let length = UInt32(field.utf8.count).bigEndian
            withUnsafeBytes(of: length) { data.append(contentsOf: $0) }
            data.append(contentsOf: field.utf8)
        }
        return data
    }

    private static func routeBinding(
        _ prefix: Data, generation: Int64, revision: String, evidenceSHA256: String, selectionID: UUID?
    ) throws -> Data {
        var fields = [String(generation), revision, evidenceSHA256]
        if let selectionID {
            fields.append(selectionID.uuidString.lowercased())
        }
        return try binding(prefix, appending: fields)
    }

    private static func routeBinding(_ prefix: Data, route: InferenceConnectionService.Route, selectionID: UUID?) throws -> Data {
        try routeBinding(
            prefix, generation: route.generation, revision: route.revision, evidenceSHA256: route.evidenceSHA256, selectionID: selectionID
        )
    }

    private static func requestBinding(_ prefix: Data, selectionID: UUID?) throws -> Data {
        guard let selectionID else {
            return prefix
        }
        return try binding(prefix, appending: [selectionID.uuidString.lowercased()])
    }

    func find(
        scope: Scope, credential: Data, binding: Data, on transaction: any Database, pending: PendingLookup
    ) async throws -> Command? {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let completedOnly: SQLQueryString = if case .skip = pending { "AND receipt IS NOT NULL" } else { "" }
        let row = try await sql.raw("""
            SELECT id, connection_id, revision_id, credential_selection_audit_id, key_id, credential_mac, receipt
            FROM inference_credential_commands
            WHERE group_id = \(bind: scope.groupID) AND target_id = \(bind: scope.targetID)
                AND operation = \(bind: scope.operation.rawValue) AND request_id = \(bind: scope.requestID)
                AND actor_issuer = \(bind: scope.actor.issuer) AND actor_subject = \(bind: scope.actor.subject)
                \(completedOnly)
            """)
            .first(decoding: Row.self)
        guard let row else {
            return nil
        }
        guard row.code.count == Self.tagLength * 2 else { throw Failure.unavailable }
        let receipt = try row.receipt.map {
            try JSONDecoder().decode(InferenceConnectionService.Metadata.self, from: Data($0.utf8))
        }
        let pinned: Data?
        if let receipt {
            // The immutable receipt supplies the route that was active at commit, even after a deployment change.
            guard let generation = receipt.routeGeneration, let revision = receipt.routeRevision, let digest = receipt.evidenceSHA256 else {
                throw Failure.unavailable
            }
            pinned = try Self.routeBinding(
                binding, generation: generation, revision: revision, evidenceSHA256: digest, selectionID: row.selectionID
            )
        } else if case .verify(let route?) = pending {
            pinned = try Self.routeBinding(binding, route: route, selectionID: row.selectionID)
        } else {
            // Without a configured route, the request proof suffices to classify the retry.
            pinned = nil
        }
        let proofBinding = try pinned ?? Self.requestBinding(binding, selectionID: row.selectionID)
        let code = pinned == nil ? row.code.prefix(Self.tagLength) : row.code.suffix(Self.tagLength)
        let tag = CredentialEncryption.RequestTag(keyID: row.keyID, code: Data(code))
        guard try authentication.matchesRequest(tag, credential: credential, binding: proofBinding) else {
            throw Failure.keyReused
        }
        return Command(id: row.id, connectionID: row.connectionID, revisionID: row.revisionID, selectionID: row.selectionID, receipt: receipt)
    }

    func insert(
        scope: Scope,
        target: (connectionID: UUID, selectionID: UUID?),
        payload: (credential: Data, binding: Data),
        route: InferenceConnectionService.Route,
        on transaction: any Database
    ) async throws -> Command {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase else { throw Failure.unavailable }
        let requestBinding = try Self.requestBinding(payload.binding, selectionID: target.selectionID)
        let pinned = try Self.routeBinding(payload.binding, route: route, selectionID: target.selectionID)
        // Keep the request proof first and the route-bound proof second.
        let requestTag = try authentication.tagRequest(credential: payload.credential, binding: requestBinding)
        let routeTag = try authentication.tagRequest(credential: payload.credential, binding: pinned)
        let code = requestTag.code + routeTag.code
        let command = Command(id: UUID(), connectionID: target.connectionID, revisionID: UUID(), selectionID: target.selectionID, receipt: nil)
        try await sql.raw("""
            INSERT INTO inference_credential_commands
                (id, group_id, connection_id, operation, target_id, actor_issuer, actor_subject, request_id, revision_id,
                    credential_selection_audit_id, key_id, credential_mac)
            VALUES (\(bind: command.id), \(bind: scope.groupID), \(bind: command.connectionID), \(bind: scope.operation.rawValue),
                \(bind: scope.targetID), \(bind: scope.actor.issuer), \(bind: scope.actor.subject), \(bind: scope.requestID),
                \(bind: command.revisionID), \(bind: command.selectionID), \(bind: requestTag.keyID), \(bind: code))
            """)
            .run()
        return command
    }

    func complete(
        _ command: Command, receipt: InferenceConnectionService.Metadata, route: InferenceConnectionService.Route, on transaction: any Database
    ) async throws {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase,
              receipt.id == command.connectionID, receipt.credentialRevision == command.revisionID,
              receipt.routeGeneration == route.generation, let revision = receipt.routeRevision, let digest = receipt.evidenceSHA256,
              route.revision.utf8.elementsEqual(revision.utf8), route.evidenceSHA256.utf8.elementsEqual(digest.utf8) else {
            throw Failure.unavailable
        }
        let encoded = try JSONEncoder().encode(receipt)
        let inserted = try await sql.raw("""
            UPDATE inference_credential_commands SET receipt = \(bind: String(decoding: encoded, as: UTF8.self))
            WHERE id = \(bind: command.id) AND connection_id = \(bind: command.connectionID)
                AND revision_id = \(bind: command.revisionID) AND receipt IS NULL
            RETURNING id
            """)
            .first()
        guard inserted != nil else { throw Failure.unavailable }
    }
}
