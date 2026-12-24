// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


extension Controller {
    private static func credentialAssignmentResponse(
        _ assignment: InferenceConnectionService.CredentialAssignmentChoice
    ) -> Components.Schemas.GroupInferenceCredentialAssignment {
        .init(id: assignment.id.uuidString, versionId: assignment.versionID.uuidString, label: assignment.label)
    }

    func getInferenceConnectionCredentialSelection(
        _ input: Operations.GetInferenceConnectionCredentialSelection.Input
    ) async throws -> Operations.GetInferenceConnectionCredentialSelection.Output {
        try await inferenceOperation { runtime in
            let limit = input.query.limit ?? 50
            guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid credential choice limit") }
            let state = try await runtime.service.credentialSelectionState(
                groupID: Self.inferenceID(input.path.groupId),
                connectionID: Self.inferenceID(input.path.connectionId),
                page: .init(after: input.query.afterId.map(Self.inferenceID), limit: limit)
            )
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(.init(
                supportsTeamOwnedCredential: state.supportsTeamOwnedCredential,
                credentialSelectionId: state.epoch?.uuidString,
                selectedAssignment: state.selectedAssignment.map(Self.credentialAssignmentResponse),
                choices: state.choices.map(Self.credentialAssignmentResponse)
            ))))
        }
    }

    func selectInferenceConnectionCredential(
        _ input: Operations.SelectInferenceConnectionCredential.Input
    ) async throws -> Operations.SelectInferenceConnectionCredential.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        return try await inferenceOperation { runtime in
            let selection: InferenceConnectionService.CredentialSelection = switch (body.platformAssignmentId, body.platformVersionId) {
            case (nil, nil):
                .teamOwned
            case let (assignmentID?, versionID?):
                .assigned(assignmentID: try Self.inferenceID(assignmentID), versionID: try Self.inferenceID(versionID))
            default:
                throw ServerError.badRequest("A credential assignment and its exact version must be supplied together")
            }
            let epoch = try await runtime.service.selectCredential(.init(
                groupID: Self.inferenceID(input.path.groupId),
                connectionID: Self.inferenceID(input.path.connectionId),
                expectedSelectionID: body.expectedSelectionId.map(Self.inferenceID),
                selection: selection
            ))
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(.init(credentialSelectionId: epoch?.uuidString))))
        }
    }
}
