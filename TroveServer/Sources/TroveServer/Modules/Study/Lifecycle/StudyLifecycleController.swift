// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


extension Components.Schemas.StudyExecution {
    init(_ state: StudyLifecycle) {
        self = if !state.collectsData { .closed } else if state.isPaused { .paused } else { .active }
    }
}


extension Components.Schemas.StudyLifecycleState {
    init(_ state: StudyLifecycle) {
        self.init(
            studyId: state.studyID.uuidString.lowercased(),
            version: state.version,
            stateTag: StudyLifecycleTag.make(studyID: state.studyID, version: state.version),
            recruitment: state.recruitmentClosedAt == nil ? .open : .closed,
            execution: .init(state),
            archived: state.archivedAt != nil,
            recruitmentClosedAt: state.recruitmentClosedAt,
            pausedAt: state.pausedAt,
            dataCollectionClosedAt: state.dataCollectionClosedAt,
            archivedAt: state.archivedAt
        )
    }
}


extension Components.Schemas.StudyLifecycleTransition {
    init(_ transition: StudyLifecycle.Transition) {
        self.init(
            id: transition.id.uuidString.lowercased(),
            version: transition.version,
            command: .init(rawValue: transition.command.rawValue) ?? .pause,
            reason: transition.reason,
            policyReference: transition.policyReference,
            occurredAt: transition.occurredAt
        )
    }
}


extension Controller {
    func getStudyLifecycle(_ input: Operations.GetStudyLifecycle.Input) async throws -> Operations.GetStudyLifecycle.Output {
        let history = try await studyService.lifecycleHistory(
            studyID: input.path.studyId.requireId(),
            before: input.query.before,
            limit: input.query.limit ?? 50
        )
        return .ok(.init(
            headers: .init(cacheControl: .noStore),
            body: .json(.init(state: .init(history.state), transitions: history.transitions.map { .init($0) }, nextBefore: history.nextBefore))
        ))
    }

    func transitionStudyLifecycle(
        _ input: Operations.TransitionStudyLifecycle.Input
    ) async throws -> Operations.TransitionStudyLifecycle.Output {
        let studyID = try input.path.studyId.requireId()
        guard case .json(let body) = input.body, let command = StudyLifecycle.Command(rawValue: body.command.rawValue) else {
            throw ServerError.badRequest("Request body must name a lifecycle command")
        }
        let result = try await studyService.transitionLifecycle(studyID: studyID, .init(
            command: command,
            reason: body.reason,
            policyReference: body.policyReference,
            expectedVersion: try StudyLifecycleTag.parse(input.headers.ifMatch, studyID: studyID),
            commandID: try input.headers.idempotencyKey.requireId()
        ))
        let receipt = Components.Schemas.StudyLifecycleTransitionReceipt(transition: .init(result.transition), state: .init(result.state))
        return result.replayed ? .ok(.init(body: .json(receipt))) : .created(.init(body: .json(receipt)))
    }
}
