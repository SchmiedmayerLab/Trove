// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveFHIRContract
import ModelsR4
import TroveAPITypes


/// Prepares one receipt-bound event outside the transaction that authorized the work.
struct TaskObservationPreparation: Sendable {
    struct Prepared: Sendable {
        let receipt: TaskObservationDerivationStore.Evidence
        let receiptJSON: String
        let keyContext: SourceIdentityKeyContext
        let event: ValidatedRecord

        fileprivate init(work: TaskObservationDerivationStore.Work, event: ValidatedRecord) {
            receipt = work.evidence
            receiptJSON = work.receiptJSON
            keyContext = work.key.context
            self.event = event
        }
    }

    /// The worker's private exchange record and the acknowledgement for these exact bytes.
    struct ValidatedRecord: Sendable {
        let record: ExchangeRecord
        let validatorIdentity: String
        let sha256: String

        fileprivate init(record: ExchangeRecord, validatorIdentity: String) {
            self.record = record
            self.validatorIdentity = validatorIdentity
            self.sha256 = FHIRValidationClient.digest(record.json)
        }
    }

    struct Producer: Sendable {
        let exchange: ExchangeProducer
        let identity: OpaqueIdentityScope
        let repository: BusinessIdentifier
    }

    let artifacts: ArtifactStore
    let validator: FHIRValidationClient
    /// These facts come from worker configuration.
    let application: ApplicationDevice
    let host: HostDevice

    /// The finalizer must recheck the receipt, consent, withdrawal and source under its own locks.
    func prepare(_ work: TaskObservationDerivationStore.Work) async throws -> Prepared {
        let evidence = work.evidence
        let scope = evidence.scope
        let source = work.source
        let key = work.key.context
        let expected = try source.keyContext
        let subject = try StudyDataIdentifiers(studyID: scope.studyID).subject(enrollmentID: scope.enrollmentID)
        guard !artifacts.database.inTransaction, source.kind == .taskResponseWorker,
              source.repositoryKind == .questionnaireResponse, source.revokedAt == nil,
              source.participantID == scope.participantID, key.participantID == expected.participantID,
              key.sourceID == expected.sourceID, key.keyID == expected.keyID, key.epoch == expected.epoch,
              key.identifierRoot.utf8.elementsEqual(expected.identifierRoot.utf8), key.repository == expected.repository,
              source.participantIdentifierSystem == subject.system.rawValue, source.participantIdentifierValue == subject.value else {
            throw ServerError.forbidden
        }
        let identity = try OpaqueIdentityScope(
            root: IdentifierSystem(key.identifierRoot),
            keyID: key.keyID.uuidString.lowercased(),
            epoch: key.epoch,
            key: work.key.key
        )
        let producer = try ExchangeProducer(identityScope: identity, subject: .logical(subject), application: application, host: host)
        let questionnaire = try await loadQuestionnaire(evidence)
        let response = try await loadResponse(evidence)
        let checked = try await Self.validateRecord(
            evidence,
            pair: (questionnaire, response),
            producer: .init(exchange: producer, identity: identity, repository: expected.repository),
            validator: validator
        )
        let event = ValidatedRecord(record: checked.record, validatorIdentity: checked.validatorIdentity)
        return Prepared(work: work, event: event)
    }

    private func loadQuestionnaire(_ evidence: TaskObservationDerivationStore.Evidence) async throws -> Data {
        let instrument = evidence.admission.instrument
        guard instrument.studyID == evidence.scope.studyID,
              let publication = try await PublishedStudy.find(instrument.publicationID, on: artifacts.database),
              publication.$study.id == evidence.scope.studyID, publication.revision == instrument.revision,
              publication.artifactID == instrument.artifactID,
              try await TaskLanguageEvidence.approval(
                  publication: publication,
                  instrument: instrument,
                  language: evidence.admission.language,
                  startedAt: evidence.admission.startedAt,
                  on: artifacts.database
              ) == evidence.admission.approvalID else { throw ServerError.forbidden }
        let archive = try await TaskExportPublication.load([instrument], group: evidence.scope.groupID, using: artifacts)
        guard let bytes = archive.questionnaires[instrument.componentID]?.bytes else { throw ServerError.forbidden }
        return bytes
    }

    private func loadResponse(_ evidence: TaskObservationDerivationStore.Evidence) async throws -> Data {
        let custody = StudyArtifactScope(studyID: evidence.scope.studyID, groupID: evidence.scope.groupID)
        guard let artifact = try await StoredArtifact.find(evidence.responseArtifactID, on: artifacts.database),
              (1...FHIRValidationClient.maximumBytes).contains(artifact.byteCount) else { throw ServerError.forbidden }
        let reference = try artifact.reference()
        return try await artifacts.download(
            id: evidence.responseArtifactID,
            ownerID: evidence.scope.enrollmentID,
            purpose: .taskResponse,
            expected: (reference.key, evidence.receipt.responseSHA256),
            scope: .study(custody)
        )
    }
}


extension TaskObservationPreparation {
    /// Converts exact bytes and verifies the acknowledgement. Only store-issued work can make a receipt projection proof.
    static func validateRecord(
        _ evidence: TaskObservationDerivationStore.Evidence,
        pair: (questionnaire: Data, response: Data),
        producer: Producer,
        validator: FHIRValidationClient
    ) async throws -> (record: ExchangeRecord, validatorIdentity: String) {
        let receipt = evidence.receipt
        let admission = evidence.admission
        let subject = try StudyDataIdentifiers(studyID: evidence.scope.studyID).subject(enrollmentID: evidence.scope.enrollmentID)
        guard UUID(uuidString: receipt.id) == evidence.completionID, evidence.version > 0,
              receipt.questionnaireSHA256 == admission.instrument.sha256, receipt.language == admission.language,
              receipt.subjectIdentifier == admission.subjectIdentifier, receipt.subjectIdentifier.system == subject.system.rawValue,
              receipt.subjectIdentifier.value == subject.value else { throw ServerError.forbidden }
        let profiles = TaskQuestionnaireExtraction.declaredProfiles(in: pair.questionnaire)
        guard !profiles.isEmpty else { throw FHIRValidationClient.invalid }
        let projected = try await TaskExportObservationProjection.projectRetained(
            pair,
            digests: (receipt.questionnaireSHA256, receipt.responseSHA256),
            language: admission.language,
            receiptID: evidence.completionID,
            context: .init(
                producer: producer.exchange, subject: .logical(subject), repositoryScope: producer.repository, conversionInstant: receipt.acceptedAt
            )
        )
        let authored = try TaskResultEvidence.check(
            pair.response,
            opens: max(admission.window.start, admission.startedAt.flooredToSecond),
            cutoff: admission.window.end,
            subjectSystem: subject.system.rawValue,
            subjectValue: subject.value
        )
        guard authored == receipt.authored else { throw ServerError.forbidden }
        try TaskResultEvidence.requireReached(authored, at: receipt.acceptedAt)

        let record = projected.record
        try record.verifyVersion(in: producer.identity)
        try checkEvent(record, subject: subject, systems: producer.identity.systems, profiles: profiles)
        let validatorIdentity = try await validator.validateTaskObservationExchange(questionnaire: pair.questionnaire, exchange: record.json)
        return (record, validatorIdentity)
    }

    static func checkEvent(
        _ record: ExchangeRecord, subject: BusinessIdentifier, systems: DeploymentIdentifierSystems, profiles: Set<CollectionObservationProfile>
    ) throws {
        let graph = try ExchangeGraph(validating: record.json, kind: .active)
        let deployment = try JSONDecoder().decode(FHIRDeploymentIdentifiers.self, from: record.json)
        let (nodes, resources) = try FHIRPointProjection.index(graph.bundle.entry ?? [])
        let outputURLs = Set(record.outputFullURLs)
        let patients = nodes.filter { $0.resourceType == "Patient" }
        let responses = nodes.filter { $0.resourceType == "QuestionnaireResponse" }
        guard record.kind == .active, record.subject == subject, deployment.matches(systems), !outputURLs.isEmpty,
              Set(nodes.filter { $0.resourceType == "Observation" }.map(\.fullURL)) == outputURLs,
              nodes.allSatisfy({ ["Patient", "QuestionnaireResponse", "Device", "Observation", "Provenance"].contains($0.resourceType) }),
              patients.count == 1, let patient = patients.first?.fullURL,
              responses.count == 1, let response = responses.first?.fullURL,
              case .questionnaireResponse(let questionnaireResponse) = resources[response],
              questionnaireResponse.meta?.profile == [Profile.groveQuestionnaireResponse],
              outputURLs.allSatisfy({ url in
                  guard case .observation(let observation) = resources[url] else {
                      return false
                  }
                  return TaskQuestionnaireExtraction.permits(observation, profiles: profiles)
                      && observation.subject?.reference?.value?.string == patient
                      && observation.performer?.count == 1 && observation.performer?.first?.reference?.value?.string == patient
                      && observation.derivedFrom?.count == 1 && observation.derivedFrom?.first?.reference?.value?.string == response
              }) else { throw FHIRValidationClient.invalid }
    }
}
