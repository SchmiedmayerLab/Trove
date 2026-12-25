//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveFHIRContract
import GroveLocalization
import GroveQuestionnaire
import GroveQuestionnaireFHIR
import ModelsR4
import TroveAPITypes


/// IG conformance and supported execution are separate, mandatory publication gates.
struct QuestionnaireValidationService: Sendable {
    struct Evidence: Codable, Equatable, Sendable {
        let sha256: String
        /// The base language and the translation languages, as the Grove model of the validated resource names them.
        let language: String
        let translationLanguages: [String]
        let validatorIdentity: String
        let contractRevision: String
        let executionCapability: String
        /// Time-sensitive eligibility must not outlive the resource's effective period.
        let validUntil: Date?
    }

    /// Every finding for one exact resource. Only a `valid` result carries publication evidence.
    struct Result: Sendable {
        let status: ValidationStatus
        let sha256: String
        let language: String?
        let translationLanguages: [String]
        let validatorIdentity: String?
        let diagnostics: [ValidationDiagnostic]
        let evidence: Evidence?
    }

    static let executionCapability = "grove-questionnaire-core-v2"
    static let maximumDiagnostics = 200
    static let unsupported = ServerError(
        status: .unprocessableContent,
        title: "Unsupported Questionnaire",
        detail: "Questionnaire cannot be executed by the supported study client"
    )

    let validator: FHIRValidationClient

    /// Runs the validator and Trove's execution checks on the exact bytes. Throws only when cancelled.
    func validate(bytes: Data, evaluationInstant: Date) async throws -> Result {
        let official = try await validator.validateQuestionnaire(bytes)
        let local = Self.checkLocally(bytes, at: evaluationInstant)
        let status = ValidationStatus.combined([official.status, local.diagnostics.contains { $0.severity == .error } ? .invalid : .valid])
        let sha256 = FHIRValidationClient.digest(bytes)
        var evidence: Evidence?
        if status == .valid, let identity = official.validatorIdentity, let model = local.model {
            evidence = Evidence(
                sha256: sha256,
                language: model.language,
                translationLanguages: model.translationLanguages,
                validatorIdentity: identity,
                contractRevision: FHIRValidationClient.contractRevision,
                executionCapability: Self.executionCapability,
                validUntil: model.validUntil
            )
        }
        // A passing result without evidence lacks the validator identity or the Grove model; it establishes nothing.
        let resultStatus = evidence == nil && status == .valid ? ValidationStatus.unavailable : status
        let reasonStatus = official.status == .valid ? resultStatus : official.status
        let diagnostics = ValidationDiagnostic.ordered(
            (ValidationDiagnostic.reason(for: reasonStatus).map { [$0] } ?? []) + official.diagnostics + local.diagnostics,
            limit: Self.maximumDiagnostics
        )
        return Result(
            status: resultStatus,
            sha256: sha256,
            language: local.model?.language ?? QuestionnaireLanguages(bytes).base,
            translationLanguages: local.model?.translationLanguages ?? QuestionnaireLanguages(bytes).translations,
            validatorIdentity: official.validatorIdentity,
            diagnostics: diagnostics,
            evidence: evidence
        )
    }
}


extension QuestionnaireValidationService {
    private struct Model {
        let language: String
        let translationLanguages: [String]
        let validUntil: Date?
    }

    private static let nestingRule = "item-nesting"
    private static let resourceExtensions: Set<String> = [Canonicals.versionAlgorithm.address]

    /// Trove's extension boundary and execution subset, and the Grove model that execution reads.
    private static func checkLocally(_ bytes: Data, at instant: Date) -> (diagnostics: [ValidationDiagnostic], model: Model?) {
        guard (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else {
            // The validator reports text that is not one JSON object.
            return ([], nil)
        }
        var diagnostics = QuestionnaireExtensionBoundary.violations(in: bytes)
        guard let resource = try? JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes) else {
            // The conditions are read from the JSON, so an impossible date in one is still named by its item.
            let findings = checkEnablement(bytes)
            if !findings.contains(where: { $0.rule == "fhir-structure" }) {
                diagnostics.append(.trove(
                    "fhir-structure", path: "Questionnaire", message: "The resource cannot be read as an R4 Questionnaire."
                ))
            }
            return (diagnostics + findings, nil)
        }
        // The other checks and the Grove model call themselves for each level of items.
        let enablement = checkEnablement(bytes)
        guard !enablement.contains(where: { $0.rule == nestingRule }) else {
            return (diagnostics + enablement, nil)
        }
        diagnostics += checkResource(resource, at: instant) + checkItems(resource.item ?? []) + enablement + checkLanguage(resource)
        diagnostics += checkExtraction(resource)
        guard diagnostics.allSatisfy({ $0.severity != .error }) else {
            return (diagnostics, nil)
        }
        do {
            let questionnaire = try GroveQuestionnaire.Questionnaire(resource, clock: .fixed(at: instant, in: .gmt))
            let languages = questionnaire.languages
            guard questionnaire.metadata.language != nil, let language = languages.first else { throw unsupported }
            return (diagnostics, Model(
                language: language,
                translationLanguages: Array(languages.dropFirst()),
                validUntil: try resource.effectivePeriod?.end?.value?.asNSDate()
            ))
        } catch {
            // Converter errors can contain researcher-authored content; the finding does not repeat them.
            diagnostics.append(.trove(
                "grove-model", path: "Questionnaire", message: "The Grove questionnaire model cannot read this resource."
            ))
            return (diagnostics, nil)
        }
    }

    /// An unsupported extraction declaration does not block publication, but it stops all derived Observations.
    private static func checkExtraction(_ resource: ModelsR4.Questionnaire) -> [ValidationDiagnostic] {
        TaskQuestionnaireExtraction.unsupportedDeclarations(in: resource).map { path in
            .trove(
                "observation-extract-unsupported",
                path: path,
                message: "This Observation extraction is not supported. No Observation is derived from any answer to this Questionnaire.",
                severity: .warning,
                nextAction: "Correct the extraction declaration or remove it from this item."
            )
        }
    }

    /// Rechecks local item rules before accepting a digest-bound candidate from the same validator contract.
    static func supportsPublishedItems(_ bytes: Data) -> Bool {
        guard let resource = try? JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes) else {
            return false
        }
        let enablement = checkEnablement(bytes)
        guard !enablement.contains(where: { $0.severity == .error }) else {
            return false
        }
        return !checkItems(resource.item ?? []).contains { $0.severity == .error }
    }

    private static func checkLanguage(_ resource: ModelsR4.Questionnaire) -> [ValidationDiagnostic] {
        guard let base = resource.language?.value?.string else {
            let finding = ValidationDiagnostic.trove(
                "base-language-required",
                path: "Questionnaire.language",
                message: "Questionnaire.language must name the language of the base text.",
                nextAction: "Set Questionnaire.language, for example to en-US."
            )
            return [finding]
        }
        guard LocalizationKey(base) == nil else {
            return []
        }
        // The pinned Grove bundle names the archived file by the base language, which needs a region.
        let finding = ValidationDiagnostic.trove(
            "base-language-region",
            path: "Questionnaire.language",
            message: "The participant bundle requires a base language with a region.",
            nextAction: "Set Questionnaire.language to a language with a region, for example en-US."
        )
        return [finding]
    }

    private static func checkResource(_ resource: ModelsR4.Questionnaire, at instant: Date) -> [ValidationDiagnostic] {
        var diagnostics: [ValidationDiagnostic] = []
        if resource.status.value != .active {
            diagnostics.append(.trove(
                "status-active",
                path: "Questionnaire.status",
                message: "Only an active Questionnaire can be published.",
                nextAction: "Set Questionnaire.status to active."
            ))
        }
        if resource.implicitRules != nil {
            diagnostics.append(.trove("implicit-rules", path: "Questionnaire.implicitRules", message: "Implicit rules are not supported."))
        }
        if resource.contained?.isEmpty == false {
            diagnostics.append(.trove("contained-resources", path: "Questionnaire.contained", message: "Contained resources are not supported."))
        }
        for (index, element) in (resource.extension ?? []).enumerated()
        where !resourceExtensions.contains(element.url.value?.url.absoluteString ?? "") {
            diagnostics.append(.trove(
                "resource-extension",
                path: "Questionnaire.extension[\(index)]",
                message: "The supported study client reads no extension here other than artifact-versionAlgorithm."
            ))
        }
        for (name, boundary) in [("start", resource.effectivePeriod?.start), ("end", resource.effectivePeriod?.end)] {
            guard let value = boundary?.value else {
                continue
            }
            let path = "Questionnaire.effectivePeriod.\(name)"
            guard value.time != nil, value.timeZone != nil, let date = try? value.asNSDate() else {
                diagnostics.append(.trove("effective-period-precision", path: path, message: "The effective period needs a time and time zone."))
                continue
            }
            if name == "start" ? date > instant : date < instant {
                let message = name == "start" ? "The effective period has not started." : "The effective period has ended."
                diagnostics.append(.trove("effective-period", path: path, message: message))
            }
        }
        return diagnostics
    }

    private static func checkItems(_ children: [QuestionnaireItem]) -> [ValidationDiagnostic] {
        var diagnostics: [ValidationDiagnostic] = []
        var linkIds: Set<String> = []
        inspect(children, path: "Questionnaire", linkIds: &linkIds, diagnostics: &diagnostics)
        return diagnostics + checkUndecidedConditions(children) + checkFollowUps(children, path: "Questionnaire")
    }

    private static func inspect(
        _ children: [QuestionnaireItem], path parentPath: String, linkIds: inout Set<String>, diagnostics: inout [ValidationDiagnostic]
    ) {
        for (index, item) in children.enumerated() {
            let path = "\(parentPath).item[\(index)]"
            guard linkIds.count < QuestionnaireStructure.maximumItems else {
                diagnostics.append(.trove("item-limit", path: path, message: "The supported study client reads at most 512 items."))
                return
            }
            guard let identifier = item.linkId.value?.string, linkIds.insert(identifier).inserted else {
                diagnostics.append(.trove("link-id-unique", path: "\(path).linkId", message: "Each item needs a linkId that no other item uses."))
                continue
            }
            diagnostics += checkItem(item, path: path) + checkRecordedAnswers(item, path: path)
            inspect(item.item ?? [], path: path, linkIds: &linkIds, diagnostics: &diagnostics)
        }
    }

    /// Every condition must be one that Grove can evaluate, so that no published item stays hidden or shown by mistake.
    private static func checkEnablement(_ bytes: Data) -> [ValidationDiagnostic] {
        do {
            let structure = try QuestionnaireStructure(bytes: bytes)
            return structure.enablementFindings + structure.codingFindings
        } catch .depth {
            let message = "Items can nest at most \(QuestionnaireStructure.maximumDepth) levels."
            return [.trove(nestingRule, path: "Questionnaire", message: message, nextAction: "Move the deepest items to a higher level.")]
        } catch {
            let message = "The conditions are checked for at most \(QuestionnaireStructure.maximumItems) items "
                + "and \(ScenarioReportBudget.maximumConditions) conditions."
            return [.trove("enablement-limit", path: "Questionnaire", message: message)]
        }
    }

    /// The semantics of one item that the pinned converter would drop or that the study client does not present.
    private static func checkItem(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        var diagnostics: [ValidationDiagnostic] = []
        func add(_ rule: String, _ element: String, _ message: String) {
            diagnostics.append(.trove(rule, path: "\(path).\(element)", message: message))
        }
        let type = item.type.value
        let choice = type == .choice || type == .openChoice
        if item.answerValueSet != nil {
            add("answer-value-set", "answerValueSet", "Answer value sets are not supported; list the options in answerOption.")
        }
        if item.definition != nil {
            add("item-definition", "definition", "Item definitions are not supported.")
        }
        if item.repeats?.value?.bool == true && !choice {
            add("repeats", "repeats", "Only choice items can repeat.")
        }
        if type == .group && item.required?.value?.bool == true {
            add("required-group", "required", "Required groups are not supported; mark the questions in the group as required.")
        }
        if choice && item.initial?.allSatisfy({ if case .coding = $0.value { true } else { false } }) == false {
            add("choice-initial", "initial", "Initial values of choice items must be codings.")
        }
        if type == nil || [.attachment, .reference, .question].contains(type) {
            add("item-type", "type", "The supported study client does not present this item type.")
        }
        return choice ? diagnostics + checkOptions(item, path: path) : diagnostics
    }

    /// The options that a participant could not select, or whose answer the server could not process.
    private static func checkOptions(_ item: QuestionnaireItem, path: String) -> [ValidationDiagnostic] {
        let extracted = isExtracted(item)
        return (item.answerOption ?? []).enumerated().compactMap { index, option in
            let path = "\(path).answerOption[\(index)]"
            return switch option.value {
            case .coding:
                nil
            case .reference:
                .trove("choice-option-type", path: path, message: "An option must be a coding, a string, an integer, a date or a time.")
            default:
                // Grove derives an observation from a coded answer only, so the accepted response could not be processed.
                extracted
                    ? .trove("choice-option-extraction", path: path, message: "A question extracted as an observation needs coded options.")
                    : nil
            }
        }
    }

    private static func isExtracted(_ item: QuestionnaireItem) -> Bool {
        (item.extension ?? []).contains { element in
            guard element.url.value?.url.absoluteString == QuestionnaireExtensionBoundary.observationExtract else {
                return false
            }
            if case .boolean(let flag) = element.value, flag.value?.bool == false {
                return false
            }
            return true
        }
    }
}
