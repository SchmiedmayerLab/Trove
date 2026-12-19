// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveLLM
import TroveAPIServer


extension StudyService {
    private static func hostedAccounting(
        _ claim: HostedAuthoringClaim, gate: HostedAuthoringDispatchGate, on database: any Database
    ) -> HostedAuthoringInference.Accounting {
        let release: @Sendable () async throws -> Void = {
            guard await gate.close() == .notForwarded else {
                return
            }
            try await HostedAuthoringUsage.settle(claim.reservation, as: .notSent, on: database)
        }
        return .init(
            reserve: { budget, _ in
                guard budget.inputTokens == claim.budget.inputTokens, budget.outputTokens == claim.budget.outputTokens else {
                    throw HostedAuthoringInference.Rejection.invalidBudget
                }
            },
            releaseUnattempted: release,
            reconcile: { receipt in
                guard await gate.close() == .possiblySent else {
                    try await release()
                    throw HostedAuthoringInference.Rejection.providerFailure
                }
                let input = receipt.counts.inputTokens.map(Int64.init)
                let output = receipt.counts.outputTokens.map(Int64.init)
                if receipt.isFinal, let input, let output {
                    try await HostedAuthoringUsage.settle(claim.reservation, as: .measured(.init(input: input, output: output)), on: database)
                } else if (input ?? 0) > Int64(claim.budget.inputTokens) || (output ?? 0) > Int64(claim.budget.outputTokens) {
                    try await HostedAuthoringUsage.settle(claim.reservation, as: .uncertainOverrun(input: input, output: output), on: database)
                }
            }
        )
    }

    func reviewHostedAuthoringProposal(
        _ target: HostedAuthoringTarget, connectionID: UUID, connections: InferenceConnectionService
    ) async throws -> Components.Schemas.AuthoringJob {
        let actor = try AuthContext.checkIsResearcher()
        guard actor.delegationID == nil else { throw ServerError.forbidden }
        let measurement = try await measureHostedAuthoringInput(target)
        let claim = try await claimHostedAuthoringInput(measurement, connectionID: connectionID, connections: connections)
        let deadline = ContinuousClock.now + claim.route.timeout
        var current = claim
        var correction: HostedAuthoringCorrection?
        while true {
            let context = HostedCandidateContext(claim: current, connections: connections)
            let proposal = try await generateHostedDraft(context, actor: actor, correction: correction, deadline: deadline)
            let passages = try JSONDecoder().decode(AuthoringJobRecord.PassageMap.self, from: current.passages).passages
            guard let next = try HostedAuthoringCorrection.next(for: proposal, passages: passages) else {
                try Task.checkCancellation()
                return try await createHostedAuthoringCandidate(context, proposal: proposal)
            }
            if correction == nil {
                try await preflightHostedCorrection(next)
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HostedAuthoringInference.Rejection.cancelled }
            current = try await claimHostedAuthoringInput(
                measurement, connectionID: connectionID, connections: connections, after: current, correctionsNeeded: next.count
            )
            correction = next
        }
    }

    private func generateHostedDraft(
        _ context: HostedCandidateContext, actor: AuthContext, correction: HostedAuthoringCorrection?, deadline: ContinuousClock.Instant
    ) async throws -> HostedAuthoringInference.Proposal {
        let claim = context.claim
        let gate = HostedAuthoringDispatchGate(
            endpoint: claim.route.endpoint,
            operation: .responses,
            maximumBodyBytes: claim.route.maximumWireBytes,
            deadline: deadline,
            validateBody: { bytes in
                try HostedAuthoringWireRequest.validate(bytes, claim: claim)
            },
            authorize: { handoff in
                try await AuthContext.$current.withValue(actor) {
                    try await self.authorizeHostedDispatch(context, handoff: handoff)
                }
            }
        )
        let accounting = Self.hostedAccounting(claim, gate: gate, on: repository.database)
        do {
            return try await hostedProposal(for: context, gate: gate, accounting: accounting, correction: correction, deadline: deadline)
        } catch {
            // This also covers parsing or session setup failures before the adapter can invoke its accounting hooks.
            try await Task { try await accounting.releaseUnattempted() }.value
            throw error
        }
    }

    private func hostedProposal(
        for context: HostedCandidateContext,
        gate: HostedAuthoringDispatchGate,
        accounting: HostedAuthoringInference.Accounting,
        correction: HostedAuthoringCorrection?,
        deadline: ContinuousClock.Instant
    ) async throws -> HostedAuthoringInference.Proposal {
        let claim = context.claim
        let route = claim.route
        let map = try JSONDecoder().decode(AuthoringJobRecord.PassageMap.self, from: claim.passages)
        let inference = HostedAuthoringInference(budget: claim.budget, correction: correction) { outputLimit in
            let credential = try await context.connections.readHostedCredential(claim.credential) { handoff in
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw HostedAuthoringInference.Rejection.cancelled }
                try await self.authorizeHostedDispatch(context) {
                    guard ContinuousClock.now < deadline else { throw HostedAuthoringInference.Rejection.cancelled }
                    try await handoff()
                }
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw HostedAuthoringInference.Rejection.cancelled }
            return try await route.makeSession(credential, outputLimit, gate)
        }
        return try await withThrowingTaskGroup(of: HostedAuthoringInference.Proposal.self) { group in
            group.addTask {
                try await inference.propose(
                    passages: map.passages,
                    document: .init(bytes: claim.source, format: claim.format),
                    componentID: claim.binding.target.componentID,
                    accounting: accounting,
                    authorize: { try Task.checkCancellation() }
                )
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                _ = await gate.close()
                throw HostedAuthoringInference.Rejection.cancelled
            }
            defer { group.cancelAll() }
            guard let proposal = try await group.next() else { throw HostedAuthoringInference.Rejection.incomplete }
            return proposal
        }
    }
}
