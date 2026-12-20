//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveQuestionnaireExtraction
import ModelsR4
import TroveAPITypes


/// Projects the approved questionnaire's accepted response through Grove's exchange path.
/// The caller supplies the exact, already validated pair, its accepted receipt ID and the trusted context for that response.
/// The result is ready for exchange validation. Publication, receipt custody and disclosure stay with the caller.
enum QuestionnaireObservationProjection {
    enum Failure: Error, Equatable {
        case sizeLimit
        case wrongResourceType
        case questionnaireVersionMismatch
        case subjectMismatch
        case missingRecord
    }

    struct Context: Sendable {
        let producer: ExchangeProducer
        let subject: Subject
        let repositoryScope: BusinessIdentifier
        let conversionInstant: Date
    }

    static func project(
        questionnaire: Data,
        response: Data,
        acceptedReceiptID: UUID,
        context: Context
    ) async throws -> (record: ExchangeRecord, bundle: ExchangeGraph) {
        let limit = EventSubmissionLimits.maximumEventBytes
        guard !questionnaire.isEmpty, !response.isEmpty, questionnaire.count <= limit,
              response.count <= limit - questionnaire.count else {
            throw Failure.sizeLimit
        }
        let (definition, answers) = try decodePair(questionnaire: questionnaire, response: response)
        // Grove replaces the response subject with the producer's Patient in the exchange copy.
        guard matches(answers.subject, subject: context.subject) else {
            throw Failure.subjectMismatch
        }

        let exporter = QuestionnaireFHIRExporter(producer: context.producer, repositoryScope: context.repositoryScope)
        let submission = QuestionnaireFHIRExporter.Record(
            questionnaire: definition, response: answers, nativeSubmissionID: acceptedReceiptID.uuidString.lowercased()
        )
        var projected: ExchangeRecord?
        try await exporter.export([submission], at: context.conversionInstant) { result in
            switch result.outcome {
            case .record(let record): projected = record
            case .refused(let error): throw error
            }
        }
        guard let record = projected else { throw Failure.missingRecord }
        guard record.subject == context.subject.identifier else { throw Failure.subjectMismatch }
        guard record.json.count <= limit else { throw Failure.sizeLimit }

        var packer = ExchangeBundlePacker(kind: .active, maximumRecords: 1)
        guard try packer.insert(record) == .inserted else { throw Failure.missingRecord }
        guard try packer.bundleByteCount(packedAt: context.conversionInstant) <= EventSubmissionLimits.maximumBundleBytes else {
            throw Failure.sizeLimit
        }
        return (record, try packer.bundle(packedAt: context.conversionInstant))
    }

    private static func decodePair(
        questionnaire: Data, response: Data
    ) throws -> (Questionnaire, QuestionnaireResponse) {
        let decoder = JSONDecoder()
        guard let definition = try decoder.decode(ResourceProxy.self, from: questionnaire).get(if: Questionnaire.self),
              let answers = try decoder.decode(ResourceProxy.self, from: response).get(if: QuestionnaireResponse.self) else {
            throw Failure.wrongResourceType
        }
        guard let identity = definition.canonicalIdentity, identity == answers.questionnaireCanonicalIdentity else {
            throw Failure.questionnaireVersionMismatch
        }
        return (definition, answers)
    }

    private static func matches(_ reference: Reference?, subject: Subject) -> Bool {
        guard let reference else {
            return false
        }
        if let literal = reference.reference {
            guard reference.identifier == nil, reference.type == nil || reference.type?.value?.url.absoluteString == "Patient",
                  case .bundled(_, let patient) = subject, let id = patient.id?.value?.string else {
                return false
            }
            return literal.value?.string == "Patient/\(id)"
        }
        guard reference.type?.value?.url.absoluteString == "Patient", let identifier = reference.identifier else {
            return false
        }
        return (try? BusinessIdentifier(identifier)) == subject.identifier
    }
}
