//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import TroveAPITypes


struct InferenceCommand: AsyncParsableCommand {
    struct CreateInferenceConnection: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "create",
            abstract: "Create an inactive connection with its initial credential."
        )
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var credential: InferenceCredentialOptions
        @Option(help: "The group that will own the connection.", transform: CLIInput.uuid) var group: UUID
        @Option(help: "The maintainer-registered route ID.") var route: String
        @Option(help: "The connection label.") var label: String
        @Option(help: "The platform default revision returned by inference routes.", transform: CLIInput.uuid) var defaultRevision: UUID?
        @Option(help: "The team grant sequence returned by inference routes.") var grantSequence: String?

        func selectedDefaultGrant() throws -> Components.Schemas.InferenceDefaultGrant? {
            guard defaultRevision != nil || grantSequence != nil else {
                return nil
            }
            guard let defaultRevision, let grantSequence, let value = Int64(grantSequence), value > 0,
                  String(value) == grantSequence else { throw CLIError.invalidInput }
            return .init(groupId: group.uuidString, defaultRevision: defaultRevision.uuidString, grantSequence: grantSequence)
        }

        mutating func run() async throws {
            let input = Components.Schemas.InferenceConnectionCreateInput(
                routeId: route,
                defaultGrant: try selectedDefaultGrant(),
                label: label,
                credential: try credential.read(bearerFromStdin: connection.tokenStdin),
                requestedPurpose: .questionnaireAuthoring
            )
            let client = try await connection.client()
            try CLIInput.write(try await client.createInferenceConnection(group: group, key: credential.idempotencyKey, input: input))
        }
    }

    struct ListInferenceRoutes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "routes", abstract: "List inference routes available to the team.")
        @OptionGroup var connection: ConnectionOptions
        @Option(help: "The group that owns the connections.", transform: CLIInput.uuid) var group: UUID

        mutating func run() async throws {
            let client = try await connection.client()
            try CLIInput.write(try await client.listInferenceRoutes(group: group))
        }
    }

    struct GetInferenceConnection: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Read connection metadata.")
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget

        mutating func run() async throws {
            let client = try await connection.client()
            try CLIInput.write(try await client.getInferenceConnection(group: target.group, id: target.id))
        }
    }

    struct RotateInferenceCredential: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rotate", abstract: "Install a new credential version.")
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget
        @OptionGroup var credential: InferenceCredentialOptions

        mutating func run() async throws {
            let input = try credential.read(bearerFromStdin: connection.tokenStdin)
            let client = try await connection.client()
            try CLIInput.write(try await client.rotateInferenceCredential(
                group: target.group, id: target.id, key: credential.idempotencyKey, credential: input
            ))
        }
    }

    struct DisableInferenceConnection: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable a connection.")
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget

        mutating func run() async throws {
            let client = try await connection.client()
            try await client.disableInferenceConnection(group: target.group, id: target.id)
        }
    }

    struct ApproveInferencePolicy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "approve",
            abstract: "Approve the reviewed route policy for questionnaire authoring."
        )
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget
        @Option(help: "The reviewed route generation as canonical decimal text.") var routeGeneration: String
        @Option(help: "The reviewed route revision.") var routeRevision: String
        @Option(name: .customLong("evidence-sha256"), help: "The reviewed evidence SHA-256.") var evidenceSHA256: String
        @Option(help: "The exclusive approval expiry in RFC 3339 format.") var validUntil: String
        @Option(help: "JSON file containing an array of exact issuer and subject pairs.") var principalsFile: String

        mutating func run() async throws {
            let expiry: Date
            do {
                expiry = try TroveDateTranscoder().decode(validUntil)
            } catch {
                throw CLIError.invalidInput
            }
            let principals = try CLIInput.decode([Components.Schemas.InferenceApprovalPrincipal].self, file: principalsFile)
            let input = Components.Schemas.InferencePolicyApprovalInput(
                routeGeneration: routeGeneration,
                routeRevision: routeRevision,
                evidenceSHA256: evidenceSHA256,
                validUntil: expiry,
                allowedPrincipals: principals
            )
            let client = try await connection.client()
            try CLIInput.write(try await client.approveInferencePolicy(group: target.group, id: target.id, input: input))
        }
    }

    struct RevokeInferenceApproval: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "revoke", abstract: "Revoke a connection's policy approval.")
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget
        @Option(help: "The policy approval ID.", transform: CLIInput.uuid) var approval: UUID

        mutating func run() async throws {
            let client = try await connection.client()
            try await client.revokeInferenceApproval(group: target.group, id: target.id, approval: approval)
        }
    }

    struct CheckInferenceConnection: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "check", abstract: "Run the server's fixed synthetic connection check.")
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var target: InferenceTarget

        mutating func run() async throws {
            let client = try await connection.client()
            try CLIInput.write(try await client.checkInferenceConnection(group: target.group, id: target.id))
        }
    }

    struct InferenceTarget: ParsableArguments {
        @Option(help: "The group that owns the connection.", transform: CLIInput.uuid) var group: UUID
        @Argument(help: "The inference connection ID.", transform: CLIInput.uuid) var id: UUID
    }

    static let configuration = CommandConfiguration(
        commandName: "inference",
        abstract: "Manage group-owned inference connections using interactive researcher authority.",
        subcommands: [
            ListInferenceRoutes.self, CreateInferenceConnection.self, GetInferenceConnection.self, RotateInferenceCredential.self,
            DisableInferenceConnection.self, ApproveInferencePolicy.self, RevokeInferenceApproval.self, CheckInferenceConnection.self
        ]
    )
}
