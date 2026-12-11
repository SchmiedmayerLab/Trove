// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer


/// Reads a proposal from a model reply or a stored candidate, ignoring members it does not use.
///
/// The generated proposal types reject unknown members wherever they decode. Request bodies keep that
/// rejection; a model reply with an additional member is still a usable proposal, and a stored candidate
/// stays readable after a schema change, so both read through these shapes and convert to the generated types.
struct AuthoringProposalShape: Decodable {
    struct Instrument: Decodable {
        struct Content: Decodable {
            let questionnaire: String
        }

        let name: String
        let data: Content
        let administrationLanguages: Components.Schemas.AdministrationLanguages?
    }

    struct Citation: Decodable {
        let linkId: String
        let option: String?
        let language: String
        let location: String
        let quote: String
    }

    struct Scenario: Decodable {
        struct Behavior: Decodable {
            struct Instance: Decodable {
                let path: String
                let index: Int
            }

            let path: String
            let instance: [Instance]
            let state: Components.Schemas.AuthoringBehavior.StatePayload
        }

        let name: String
        let response: String
        let expected: [Behavior]
    }

    let instrument: Instrument
    let citations: [Citation]
    let unresolved: [String]
    let scenarios: [Scenario]

    func proposal(componentID: String) -> Components.Schemas.AuthoringCandidateInput {
        .init(
            componentId: componentID,
            instrument: .init(
                name: instrument.name,
                data: .init(questionnaire: instrument.data.questionnaire),
                administrationLanguages: instrument.administrationLanguages
            ),
            citations: citations.map {
                .init(linkId: $0.linkId, option: $0.option, language: $0.language, location: $0.location, quote: $0.quote)
            },
            unresolved: unresolved,
            scenarios: scenarios.map { scenario in
                .init(
                    name: scenario.name,
                    response: scenario.response,
                    expected: scenario.expected.map { behavior in
                        .init(
                            path: behavior.path,
                            instance: behavior.instance.map { .init(path: $0.path, index: $0.index) },
                            state: behavior.state
                        )
                    }
                )
            }
        )
    }
}


/// A stored candidate, read with ``AuthoringProposalShape`` and diagnostics that ignore unknown members.
struct StoredAuthoringCandidate: Decodable {
    struct Proposal: Decodable {
        let componentId: String
        let shape: AuthoringProposalShape

        init(from decoder: any Decoder) throws {
            struct Identifier: Decodable {
                let componentId: String
            }
            componentId = try Identifier(from: decoder).componentId
            shape = try AuthoringProposalShape(from: decoder)
        }
    }

    struct Diagnostic: Decodable {
        let severity: Components.Schemas.ValidationDiagnostic.SeverityPayload
        let source: Components.Schemas.ValidationDiagnostic.SourcePayload
        let rule: String
        let path: String
        let language: String?
        let componentId: String?
        let message: String
        let nextAction: String?

        var value: Components.Schemas.ValidationDiagnostic {
            .init(
                severity: severity, source: source, rule: rule, path: path,
                language: language, componentId: componentId, message: message, nextAction: nextAction
            )
        }
    }

    struct Evidence: Decodable {
        let responseDigest: String
        let diagnostics: [Diagnostic]
        let behaviorMatched: Bool
        let status: Components.Schemas.ValidationStatus
        let validatorIdentity: String?
    }

    let proposal: Proposal
    let questionnaireDigest: String
    let expiresAt: Date
    let evaluator: String
    let validatorIdentity: String?
    let diagnostics: [Diagnostic]
    let validation: Components.Schemas.ValidationStatus
    let evidence: [Evidence]

    var value: Components.Schemas.AuthoringCandidate {
        .init(
            proposal: proposal.shape.proposal(componentID: proposal.componentId),
            questionnaireDigest: questionnaireDigest,
            expiresAt: expiresAt,
            evaluator: evaluator,
            validatorIdentity: validatorIdentity,
            diagnostics: diagnostics.map(\.value),
            validation: validation,
            evidence: evidence.map {
                .init(
                    responseDigest: $0.responseDigest,
                    diagnostics: $0.diagnostics.map(\.value),
                    behaviorMatched: $0.behaviorMatched,
                    status: $0.status,
                    validatorIdentity: $0.validatorIdentity
                )
            }
        )
    }
}
