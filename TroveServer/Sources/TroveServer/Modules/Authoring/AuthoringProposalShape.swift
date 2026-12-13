// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import TroveAPIServer
import TroveAPITypes


/// The health data component member of a request body, read only to reject members it does not declare.
struct HealthDataComponentShape: Decodable {
    private enum CodingKeys: String, CodingKey {
        case data
    }

    init(from decoder: any Decoder) throws {
        _ = try decoder.container(keyedBy: CodingKeys.self).decode(Content.self, forKey: .data)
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
                severity: severity,
                source: source,
                rule: rule,
                path: path,
                language: language,
                componentId: componentId,
                message: message,
                nextAction: nextAction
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


/// Reads a proposal from a request body, a model reply or a stored candidate.
///
/// A request body sets `CodingUserInfoKey.rejectsUnknownMembers`, so a member these shapes do not declare is rejected.
/// A model reply or a stored candidate decodes without it: a reply with an additional member is still a usable
/// proposal, and a stored candidate stays readable after a schema change.
struct AuthoringProposalShape: Decodable {
    private enum CodingKeys: String, CodingKey {
        case instrument, citations, unresolved, scenarios
    }

    static let members: Set<String> = ["componentId", "instrument", "citations", "unresolved", "scenarios"]

    let instrument: Instrument
    let citations: [Citation]
    let unresolved: [String]
    let scenarios: [Scenario]

    init(from decoder: any Decoder) throws {
        // A request names the target component; a model reply may carry any value, which the caller replaces.
        try decoder.rejectUnknownMembers(Self.members)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        instrument = try container.decode(Instrument.self, forKey: .instrument)
        citations = try container.decode([Citation].self, forKey: .citations)
        unresolved = try container.decode([String].self, forKey: .unresolved)
        scenarios = try container.decode([Scenario].self, forKey: .scenarios)
    }

    func proposal(componentID: String) -> Components.Schemas.AuthoringCandidateInput {
        .init(
            componentId: componentID,
            instrument: .init(
                name: instrument.name,
                data: .init(questionnaire: instrument.data.questionnaire),
                administrationLanguages: instrument.administrationLanguages
            ),
            citations: citations.map {
                .init(linkId: $0.linkId, path: $0.path, option: $0.option, language: $0.language, location: $0.location, quote: $0.quote)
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


extension AuthoringProposalShape {
    struct Instrument: Decodable {
        private enum CodingKeys: String, CodingKey {
            case name, data, administrationLanguages
        }

        static let members: Set<String> = ["name", "data", "administrationLanguages"]

        let name: String
        let data: Content
        let administrationLanguages: Components.Schemas.AdministrationLanguages?

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            data = try container.decode(Content.self, forKey: .data)
            administrationLanguages = try container.decodeIfPresent(Components.Schemas.AdministrationLanguages.self, forKey: .administrationLanguages)
        }
    }

    struct Citation: Decodable {
        private enum CodingKeys: String, CodingKey {
            case linkId, path, option, language, location, quote
        }

        static let members: Set<String> = ["linkId", "path", "option", "language", "location", "quote"]

        let linkId: String?
        let path: String?
        let option: String?
        let language: String
        let location: String
        let quote: String

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            linkId = try container.decodeIfPresent(String.self, forKey: .linkId)
            path = try container.decodeIfPresent(String.self, forKey: .path)
            option = try container.decodeIfPresent(String.self, forKey: .option)
            language = try container.decode(String.self, forKey: .language)
            location = try container.decode(String.self, forKey: .location)
            quote = try container.decode(String.self, forKey: .quote)
        }
    }

    struct Scenario: Decodable {
        private enum CodingKeys: String, CodingKey {
            case name, response, expected
        }

        static let members: Set<String> = ["name", "response", "expected"]

        let name: String
        let response: String
        let expected: [Behavior]

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            response = try container.decode(String.self, forKey: .response)
            expected = try container.decode([Behavior].self, forKey: .expected)
        }
    }
}


extension AuthoringProposalShape.Instrument {
    struct Content: Decodable {
        private enum CodingKeys: String, CodingKey {
            case questionnaire
        }

        static let members: Set<String> = ["questionnaire"]

        let questionnaire: String

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            questionnaire = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .questionnaire)
        }
    }
}


extension AuthoringProposalShape.Scenario {
    struct Behavior: Decodable {
        private enum CodingKeys: String, CodingKey {
            case path, instance, state
        }

        static let members: Set<String> = ["path", "instance", "state"]

        let path: String
        let instance: [Instance]
        let state: Components.Schemas.AuthoringBehavior.StatePayload

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            instance = try container.decode([Instance].self, forKey: .instance)
            state = try container.decode(Components.Schemas.AuthoringBehavior.StatePayload.self, forKey: .state)
        }
    }
}


extension AuthoringProposalShape.Scenario.Behavior {
    struct Instance: Decodable {
        private enum CodingKeys: String, CodingKey {
            case path, index
        }

        static let members: Set<String> = ["path", "index"]

        let path: String
        let index: Int

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            index = try container.decode(Int.self, forKey: .index)
        }
    }
}


extension HealthDataComponentShape {
    struct Content: Decodable {
        private enum CodingKeys: String, CodingKey {
            case historicalDataCollection
        }

        static let members: Set<String> = ["sampleTypes", "historicalDataCollection"]

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
            _ = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(History.self, forKey: .historicalDataCollection)
        }
    }
}


extension HealthDataComponentShape.Content {
    struct History: Decodable {
        static let members: Set<String> = ["enabled", "startDate"]

        init(from decoder: any Decoder) throws {
            try decoder.rejectUnknownMembers(Self.members)
        }
    }
}
