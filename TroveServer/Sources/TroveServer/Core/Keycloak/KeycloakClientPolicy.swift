//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import TroveAPIServer


/// Deployment-owned registration policy. A caller cannot select its access mode.
struct KeycloakClientPolicy: Sendable {
    enum Access: Sendable {
        case interactive
        case delegatedDraft
    }

    static let defaultDashboardClientID = "trove-web"
    static let production = Self.configured()

    let clients: [String: Access]
    let dashboardClientID: String
    /// With an identity provider, only a session that signed in through it holds researcher, team
    /// and administrator authority. Other sessions keep the participant role alone.
    let identityProvider: String?

    /// The registration that the process environment configures.
    static func configured(environment: [String: String], development: Bool) -> Self {
        configured(
            dashboardClientID: environment["VITE_KEYCLOAK_CLIENT_ID"] ?? defaultDashboardClientID,
            development: development,
            identityProvider: environment["KEYCLOAK_IDENTITY_PROVIDER"]
        )
    }

    static func configured(
        dashboardClientID: String = defaultDashboardClientID, development: Bool = false, identityProvider: String? = nil
    ) -> Self {
        precondition(
            identityProvider.map { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace }) } ?? true,
            "KEYCLOAK_IDENTITY_PROVIDER must name the alias of the identity provider"
        )
        var clients: [String: Access] = [
            "trove-app": .interactive, "trove-cli": .interactive, "trove-draft-editor": .delegatedDraft
        ]
        if development { clients["trove-dev-cli"] = .interactive }
        precondition(
            !dashboardClientID.isEmpty && !dashboardClientID.contains(where: { $0.isWhitespace })
                && dashboardClientID != "trove-dev-cli" && clients[dashboardClientID] == nil,
            "VITE_KEYCLOAK_CLIENT_ID must name a distinct dashboard client"
        )
        clients[dashboardClientID] = .interactive
        return Self(clients: clients, dashboardClientID: dashboardClientID, identityProvider: identityProvider)
    }


    /// Deny by default, including new operations and tokens carrying unrelated roles.
    static func draftPermission(for operationID: String) -> DraftPermission? {
        switch operationID {
        case Operations.GetAuthoringJob.id: .inspect
        case Operations.GetStudiesStudyId.id, Operations.GetStudiesStudyIdComponents.id,
             Operations.GetStudiesStudyIdComponentsInformationalComponentId.id,
             Operations.GetStudiesStudyIdComponentsQuestionnaireComponentId.id,
             Operations.GetStudiesStudyIdComponentsHealthDataComponentId.id,
             Operations.GetStudiesStudyIdComponentsComponentIdSchedules.id,
             Operations.GetStudiesStudyIdComponentsComponentIdSchedulesScheduleId.id,
             Operations.EvaluateQuestionnaireScenarios.id, Operations.PreviewQuestionnaireObservations.id:
            .inspect
        case Operations.CreateAuthoringJob.id, Operations.ExtractAuthoringJob.id,
             Operations.CreateAuthoringCandidate.id, Operations.CancelAuthoringJob.id: .edit
        case Operations.PatchStudiesStudyId.id, Operations.DeleteStudiesStudyIdComponentsComponentId.id,
             Operations.PostStudiesStudyIdComponentsInformational.id, Operations.PutStudiesStudyIdComponentsInformationalComponentId.id,
             Operations.PostStudiesStudyIdComponentsQuestionnaire.id, Operations.PutStudiesStudyIdComponentsQuestionnaireComponentId.id,
             Operations.PostStudiesStudyIdComponentsHealthData.id, Operations.PutStudiesStudyIdComponentsHealthDataComponentId.id,
             Operations.PostStudiesStudyIdComponentsComponentIdSchedules.id,
             Operations.PutStudiesStudyIdComponentsComponentIdSchedulesScheduleId.id,
             Operations.DeleteStudiesStudyIdComponentsComponentIdSchedulesScheduleId.id:
            .edit
        case Operations.ValidateStudyDraft.id, Operations.ValidateStudyComponent.id: .validate
        default: nil
        }
    }

    static func acceptsSessionID(_ sessionID: String) -> Bool {
        !sessionID.isEmpty && sessionID.utf8.count <= 255
    }

    func access(for clientID: String) throws -> Access {
        guard let access = clients[clientID] else { throw ServerError.invalidToken }
        return access
    }

    func permitsDelegation(to clientID: String) -> Bool {
        clients[clientID] == .delegatedDraft
    }

    /// Whether the session that a token belongs to signed in through the configured identity provider.
    func isBound(sessionIdentityProvider: String?) -> Bool {
        guard let identityProvider else {
            return true
        }
        return sessionIdentityProvider.map { $0.utf8.elementsEqual(identityProvider.utf8) } ?? false
    }
}
