// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation
import TroveAPIClient


struct GetStudyLifecycle: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lifecycle",
        abstract: "Read a study's lifecycle state, its state tag and a page of its transitions, newest first."
    )
    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var study: UUID
    @Option(help: "Maximum transitions per page, from 1 to 100.") var limit = 50
    @Option(help: "Continuation from the previous page of this study.") var before: Int64?

    mutating func run() async throws {
        try CLIInput.write(try await connection.client().getStudyLifecycle(study, before: before, limit: limit))
    }
}


struct TransitionStudyLifecycle: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transition",
        abstract: "Pause, resume, close recruitment, close data collection or archive a published study.",
        discussion: """
            The command applies only to the state tag you read with `trove study lifecycle`. Closing data collection is \
            final. Retry an uncertain result with the same --command-id; a changed state tag requires a new read.
            """
    )
    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var study: UUID
    @Argument(help: "pause, resume, closeRecruitment, closeDataCollection or archive.") var command: Components.Schemas.StudyLifecycleCommand
    @Option(help: "The stateTag from the lifecycle read.") var stateTag: String
    @Option(help: "Why the study changes, from 1 to 2000 characters.") var reason: String
    @Option(help: "The approval, protocol section or decision the change follows.") var policyReference: String?
    @Option(help: "A new UUID for this command; pass the same one only to retry it.", transform: CLIInput.uuid) var commandId: UUID

    mutating func run() async throws {
        let receipt = try await connection.client().transitionStudyLifecycle(
            study,
            command: command,
            stateTag: stateTag,
            reason: reason,
            policyReference: policyReference,
            commandID: commandId
        )
        try CLIInput.write(receipt)
    }
}


extension AuthoringClient {
    func getStudyLifecycle(_ study: UUID, before: Int64?, limit: Int) async throws -> Components.Schemas.StudyLifecycleHistory {
        guard (1...100).contains(limit) else { throw CLIError.invalidInput }
        return try await request(revision: nil) { client in
            let history = try await client.getStudyLifecycle(.init(
                path: .init(studyId: study.uuidString), query: .init(before: before, limit: limit)
            )).ok.body.json
            guard UUID(uuidString: history.state.studyId) == study, history.transitions.count <= limit else { throw CLIError.requestFailed }
            return history
        }
    }

    // swiftlint:disable:next function_parameter_count
    func transitionStudyLifecycle(
        _ study: UUID,
        command: Components.Schemas.StudyLifecycleCommand,
        stateTag: String,
        reason: String,
        policyReference: String?,
        commandID: UUID
    ) async throws -> Components.Schemas.StudyLifecycleTransitionReceipt {
        guard stateTag.hasPrefix("\"study-\(study.uuidString.lowercased())-lifecycle-v"), stateTag.hasSuffix("\""),
              stateTag.utf8.count <= 128, (1...2000).contains(reason.count) else { throw CLIError.invalidInput }
        return try await request(tag: stateTag) { client in
            let response = try await client.transitionStudyLifecycle(.init(
                path: .init(studyId: study.uuidString),
                headers: .init(ifMatch: stateTag, idempotencyKey: commandID.uuidString),
                body: .json(.init(command: command, reason: reason, policyReference: policyReference))
            ))
            let receipt: Components.Schemas.StudyLifecycleTransitionReceipt
            switch response {
            case .created(let created): receipt = try created.body.json
            case .ok(let replay): receipt = try replay.body.json
            default: throw CLIError.requestFailed
            }
            guard UUID(uuidString: receipt.state.studyId) == study, receipt.transition.command == command else {
                throw CLIError.requestFailed
            }
            return receipt
        }
    }
}


extension Components.Schemas.StudyLifecycleCommand: ExpressibleByArgument {}
