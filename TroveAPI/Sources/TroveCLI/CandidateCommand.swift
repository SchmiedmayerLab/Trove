// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation
import TroveAPIClient


struct SubmitCandidate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "candidate", abstract: "Submit a candidate with citations and synthetic responses.")
    @OptionGroup var options: JobOptions
    @Option var file: String

    func run() async throws {
        let proposal = try CLIInput.decode(Components.Schemas.AuthoringCandidateInput.self, file: file)
        let client = try await options.connection.client(delegated: options.draft.delegation != nil, budget: .candidateReview)
        try CLIInput.write(try await client.createCandidate(
            study: options.study, job: options.job, delegation: options.draft.delegation, proposal: proposal
        ))
    }
}

struct ApplyCandidate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "apply", abstract: "Apply the reviewed candidate to the specified draft revision.")
    @OptionGroup var options: JobOptions
    @Option(transform: CLIInput.uuid) var revision: UUID
    @Option(help: "SHA-256 of the reviewed questionnaire.") var digest: String
    @Option(name: .customLong("review-sha256"), help: "Review SHA-256 disclosed with the selected candidate.") var reviewSHA256: String

    func run() async throws {
        let client = try await options.connection.client(delegated: options.draft.delegation != nil)
        try CLIInput.write(try await client.applyCandidate(
            study: options.study,
            job: options.job,
            revision: revision,
            digest: digest,
            reviewSHA256: reviewSHA256,
            delegation: options.draft.delegation
        ))
    }
}
