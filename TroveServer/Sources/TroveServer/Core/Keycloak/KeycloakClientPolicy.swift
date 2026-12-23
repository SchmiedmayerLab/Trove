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

    /// The clients that may call the API, for each realm whose tokens the server accepts.
    let clients: [KeycloakRealm: [String: Access]]
    let dashboardClientID: String

    static func configured(dashboardClientID: String = defaultDashboardClientID, development: Bool = false) -> Self {
        var researcher: [String: Access] = ["trove-cli": .interactive, "trove-draft-editor": .delegatedDraft]
        var participant: [String: Access] = ["trove-app": .interactive]
        // The development realms' password-grant client, for the scripts of the local stacks.
        if development {
            researcher["trove-dev-cli"] = .interactive
            participant["trove-dev-cli"] = .interactive
        }
        precondition(
            !dashboardClientID.isEmpty && !dashboardClientID.contains(where: { $0.isWhitespace })
                && dashboardClientID != "trove-dev-cli"
                && researcher[dashboardClientID] == nil && participant[dashboardClientID] == nil,
            "VITE_KEYCLOAK_CLIENT_ID must name a distinct dashboard client"
        )
        researcher[dashboardClientID] = .interactive
        return Self(clients: [.researcher: researcher, .participant: participant], dashboardClientID: dashboardClientID)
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

    /// The access of a client of the realm that issued the token. A client of the other realm has none.
    func access(for clientID: String, in realm: KeycloakRealm) throws -> Access {
        guard let access = clients[realm]?[clientID] else { throw ServerError.invalidToken }
        return access
    }

    func permitsDelegation(to clientID: String) -> Bool {
        clients[.researcher]?[clientID] == .delegatedDraft
    }
}
