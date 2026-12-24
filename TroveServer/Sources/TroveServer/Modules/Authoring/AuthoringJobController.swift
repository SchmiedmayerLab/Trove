// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import TroveAPIServer


extension Controller {
    func createAuthoringJob(_ input: Operations.CreateAuthoringJob.Input) async throws -> Operations.CreateAuthoringJob.Output {
        guard case .json(let source) = input.body else { throw ServerError.jsonBodyRequired }
        let job = try await studyService.createAuthoringJob(
            studyID: input.path.studyId.requireId(), revision: DraftRevision.parse(ifMatch: input.headers.ifMatch), input: source
        )
        return .ok(.init(body: .json(job)))
    }

    func createAuthoringCandidate(_ input: Operations.CreateAuthoringCandidate.Input) async throws -> Operations.CreateAuthoringCandidate.Output {
        guard case .json(let proposal) = input.body else { throw ServerError.jsonBodyRequired }
        let job = try await studyService.createAuthoringCandidate(
            studyID: input.path.studyId.requireId(), id: input.path.jobId.requireId(), proposal: proposal
        )
        return .ok(.init(body: .json(job)))
    }

    func getAuthoringJob(_ input: Operations.GetAuthoringJob.Input) async throws -> Operations.GetAuthoringJob.Output {
        let job = try await studyService.readAuthoringJob(studyID: input.path.studyId.requireId(), id: input.path.jobId.requireId(), cancel: false)
        return .ok(.init(body: .json(job)))
    }

    func getAuthoringJobRevocation(_ input: Operations.GetAuthoringJobRevocation.Input) async throws -> Operations.GetAuthoringJobRevocation.Output {
        let outcome = try await studyService.readAuthoringJobRevocation(studyID: input.path.studyId.requireId(), id: input.path.jobId.requireId())
        return .ok(.init(body: .json(outcome)))
    }

    func cancelAuthoringJob(_ input: Operations.CancelAuthoringJob.Input) async throws -> Operations.CancelAuthoringJob.Output {
        let job = try await studyService.readAuthoringJob(studyID: input.path.studyId.requireId(), id: input.path.jobId.requireId(), cancel: true)
        return .ok(.init(body: .json(job)))
    }

    func extractAuthoringJob(_ input: Operations.ExtractAuthoringJob.Input) async throws -> Operations.ExtractAuthoringJob.Output {
        let job = try await studyService.extractAuthoringJob(studyID: input.path.studyId.requireId(), id: input.path.jobId.requireId())
        return .ok(.init(body: .json(job)))
    }
}
