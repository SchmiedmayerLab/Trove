//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveLocalization
import GroveStudyDefinition
import Testing
import TroveAPIServer
@testable import TroveServer


enum PublishedStudyFixtures {
    static let requiredConsentMarkdown = "<toggle id=\"agree\" expected-value=\"true\">I agree.</toggle>"

    /// Clinical-store tests start from accepted metadata; authoring acceptance is tested separately.
    @discardableResult
    static func createNextClinicalRevision(on database: any Database, studyId: UUID) async throws -> PublishedStudy {
        guard let study = try await Study.find(studyId, on: database) else {
            throw ServerError.notFound("Synthetic study not found")
        }
        let revision = (try await PublishedStudy.query(on: database).filter(\.$study.$id == studyId).max(\.$revision) ?? 0) + 1
        var consent = LocalizationsDictionary<String>()
        for (locale, content) in study.documentConsent {
            consent[locale] = ConsentPresentation.markdown(content: content)
        }
        return try await createPublishedStudy(
            on: database,
            studyId: studyId,
            revision: revision,
            visibility: study.visibility,
            enrollmentCondition: study.enrollmentCondition,
            title: study.details.source.title,
            consentSnapshot: consent,
            participationCriterion: study.participationCriterion,
            collectionRequirements: study.collectionRequirements,
            enrollmentPeriod: study.enrollmentPeriod,
            receivesDeviceUnitIdentifiers: study.receivesDeviceUnitIdentifiers,
            sourceLanguage: study.details.sourceLanguage.rawValue
        )
    }

    @discardableResult
    static func createPublishedStudy(
        on database: any Database,
        studyId: UUID,
        revision: Int = 1,
        visibility: StudyVisibility = .public,
        enrollmentCondition: EnrollmentConditions = .none,
        title: String = "Test Study",
        icon: String = "heart",
        consentSnapshot: LocalizationsDictionary<String> = .init([.enUS: requiredConsentMarkdown]),
        participationCriterion: StudyDefinition.ParticipationCriterion = .all([]),
        artifact: ArtifactReference? = nil,
        collectionRequirements: [CollectionRequirement] = [],
        enrollmentPeriod: EnrollmentPeriod = .ongoing,
        receivesDeviceUnitIdentifiers: Bool = false,
        instruments: [PublishedInstrument] = [],
        taskSchedules: [PublishedTaskSchedule] = [],
        sourceLanguage: String = "en",
        save: Bool = true
    ) async throws -> PublishedStudy {
        let metadata = StudyDefinition.Metadata(
            id: studyId,
            title: .init([.enUS: title]),
            icon: .systemSymbol(icon),
            explanationText: .init([.enUS: ""]),
            shortExplanationText: .init([.enUS: ""]),
            participationCriterion: participationCriterion
        )
        let retainedArtifact: ArtifactReference
        if let artifact {
            retainedArtifact = artifact
        } else {
            retainedArtifact = try await RetainedRecordFixtures.artifact(on: database, ownerID: studyId, studyID: studyId, purpose: .publication)
        }
        let published = PublishedStudy(
            studyId: studyId,
            revision: revision,
            visibility: visibility,
            enrollmentCondition: enrollmentCondition,
            metadata: metadata,
            bundleKey: retainedArtifact.key,
            bundleDigest: retainedArtifact.digest,
            artifactID: retainedArtifact.id,
            consentSnapshot: consentSnapshot,
            collectionPolicy: try .compile(
                studyID: studyId,
                revision: revision,
                requirements: collectionRequirements,
                receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers,
                enrollmentPeriod: enrollmentPeriod
            ),
            taskPlan: .init(schedules: taskSchedules),
            evidence: try evidence(instruments: instruments, sourceLanguage: sourceLanguage)
        )
        if save {
            try await database.transaction { transaction in
                try await published.save(on: transaction)
                try await StudyLifecycle.ensure(studyID: studyId, on: transaction)
            }
        }
        return published
    }

    /// Evidence of the current schema and contract, as a publication accepted by this release records it.
    static func evidence(instruments: [PublishedInstrument] = [], sourceLanguage: String = "en") throws -> PublicationEvidence {
        .init(
            definitionSchemaVersion: PublicationEvidence.currentDefinitionSchemaVersion,
            contractVersion: FHIRValidationClient.contractVersion,
            contractRevision: FHIRValidationClient.contractRevision,
            validatorIdentity: QuestionnaireWorkerReply.identity,
            executionCapability: QuestionnaireValidationService.executionCapability,
            instruments: instruments,
            readinessFacts: StudyFixtures.completeReadinessFacts(),
            sourceLanguage: try #require(LanguageTag(rawValue: sourceLanguage))
        )
    }
}


extension CollectionRequirement {
    /// The participant app's native heart-rate stream.
    static func nativeHeartRate(measurementWindow: CollectionMeasurementWindow? = nil) -> Self {
        .init(
            profile: supportedProfile,
            sourceKind: .participantApp,
            measurementWindow: measurementWindow,
            sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate"
        )
    }
}
