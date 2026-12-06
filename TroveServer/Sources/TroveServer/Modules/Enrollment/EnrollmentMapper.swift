//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import TroveAPIServer


extension Components.Schemas.EnrollmentResponse {
    init(_ model: Enrollment, lifecycle: StudyLifecycle?) throws {
        self.init(
            id: try model.requireId().uuidString,
            studyId: model.$study.id.uuidString,
            participantId: model.$participant.id.uuidString,
            currentRevision: model.currentRevision,
            stateVersion: model.stateVersion,
            enrolledAt: model.createdAt!,  // swiftlint:disable:this force_unwrapping
            endsAt: model.endsAt,
            withdrawnAt: model.withdrawnAt,
            studyExecution: lifecycle.map(Components.Schemas.StudyExecution.init) ?? .active
        )
    }

    /// Maps enrollments with the current state of their studies.
    static func list(_ models: [Enrollment], on database: any Database) async throws -> [Self] {
        let states = try await StudyLifecycle.states(of: Set(models.map(\.$study.id)), on: database)
        return try models.map { try .init($0, lifecycle: states[$0.$study.id]) }
    }
}
