//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import GroveStudyDefinition
import TroveAPIServer


extension Study {
    convenience init(_ schema: Components.Schemas.StudyCreateInput, groupId: UUID) {
        self.init(
            groupId: groupId,
            // Document locales start from the source language where the participant bundle can represent it.
            locales: Set([StudyBundleService.bundleLocalization(for: schema.sourceLanguage)].compactMap(\.self)),
            icon: schema.icon,
            details: StudyDetailData(sourceLanguage: schema.sourceLanguage, source: StudyDetailContent(title: schema.title)),
            id: UUID()
        )
    }
}

extension StudyPatch {
    init(_ schema: Components.Schemas.StudyPatchInput) throws {
        let requirements = try schema.collectionRequirements?.map(CollectionRequirement.init)
        self.init(
            locales: schema.locales.map(Set.init),
            icon: schema.icon,
            details: schema.details,
            participationCriterion: try schema.participationCriterion.map { try .init($0) },
            consent: schema.consent,
            visibility: schema.visibility,
            enrollmentCondition: schema.enrollmentConditions,
            enrollmentPeriod: schema.enrollmentPeriod,
            collectionRequirements: requirements,
            receivesDeviceUnitIdentifiers: schema.receivesDeviceUnitIdentifiers,
            readinessFacts: schema.readinessFacts
        )
    }
}

extension Components.Schemas.StudyListItem {
    init(_ model: Study) throws {
        self.init(
            id: try model.requireId().uuidString,
            title: model.details.source.title
        )
    }
}

extension Components.Schemas.StudyResponse {
    init(_ model: Study) throws {
        self.init(
            enrollmentPeriod: model.enrollmentPeriod,
            readinessFacts: model.readinessFacts,
            draftRevision: model.draftRevision.uuidString,
            collectionRequirements: model.collectionRequirements.map(Components.Schemas.CollectionRequirement.init),
            receivesDeviceUnitIdentifiers: model.receivesDeviceUnitIdentifiers,
            id: try model.requireId().uuidString,
            locales: model.locales.sorted(using: KeyPathComparator(\.description)),
            icon: model.icon,
            details: model.details,
            participationCriterion: try .init(model.participationCriterion),
            consent: model.consent,
            visibility: model.visibility,
            enrollmentConditions: model.enrollmentCondition
        )
    }
}

// MARK: - ParticipationCriterion Mapping

extension CollectionRequirement {
    init(_ schema: Components.Schemas.CollectionRequirement) throws {
        let registration = try schema.providerRegistrationId.map { value -> UUID in
            guard let id = UUID(uuidString: value) else { throw ServerError.badRequest("Invalid provider registration identifier") }
            return id
        }
        self.init(
            profile: schema.profile,
            sourceKind: schema.sourceKind == .participantApp ? .participantApp : .serverWorker,
            measurementWindow: schema.measurementWindow,
            includeWorkoutRoutes: schema.includeWorkoutRoutes ?? false,
            providerRegistrationID: registration,
            sourceTypeIdentifier: schema.sourceTypeIdentifier,
            timeBasis: schema.timeBasis,
            requirement: schema.requirement == .optional ? .optional : .required
        )
    }
}

extension Components.Schemas.CollectionRequirement {
    init(_ model: CollectionRequirement) {
        self.init(
            includeWorkoutRoutes: model.includeWorkoutRoutes,
            measurementWindow: model.measurementWindow,
            profile: model.profile,
            sourceTypeIdentifier: model.sourceTypeIdentifier,
            providerRegistrationId: model.providerRegistrationID?.uuidString.lowercased(),
            sourceKind: model.sourceKind == .participantApp ? .participantApp : .serverWorker,
            requirement: model.requirement == .optional ? .optional : .required,
            timeBasis: model.timeBasis
        )
    }
}

extension Components.Schemas.ParticipationCriterion {
    init(_ model: StudyDefinition.ParticipationCriterion) throws {
        switch model {
        case .ageAtLeast(let age):
            self = .ageAtLeast(.init(_type: .ageAtLeast, age: age))
        case .isFromRegion(let region):
            self = .isFromRegion(.init(_type: .isFromRegion, region: region.identifier))
        case .speaksLanguage(let language):
            self = .speaksLanguage(.init(_type: .speaksLanguage, language: language.languageCode?.identifier ?? language.minimalIdentifier))
        case .custom:
            throw ServerError.internalServerError("Custom participation criteria are not supported by the API")
        case .not(let criterion):
            self = .not(.init(_type: .not, criterion: try .init(criterion)))
        case .all(let criteria):
            self = .all(.init(_type: .all, criteria: try criteria.map { try .init($0) }))
        case .any(let criteria):
            self = .any(.init(_type: .any, criteria: try criteria.map { try .init($0) }))
        }
    }
}

extension StudyDefinition.ParticipationCriterion {
    /// Refuses region and language codes that no participant profile can satisfy.
    init(_ schema: Components.Schemas.ParticipationCriterion) throws {
        switch schema {
        case .ageAtLeast(let value):
            self = .ageAtLeast(value.age)
        case .isFromRegion(let value):
            guard LocaleCodes.regions.contains(value.region) else {
                throw ServerError.badRequest("Invalid region criterion, expected an ISO 3166-1 alpha-2 code such as US")
            }
            self = .isFromRegion(Locale.Region(value.region))
        case .speaksLanguage(let value):
            guard LocaleCodes.languages.contains(value.language) else {
                throw ServerError.badRequest("Invalid language criterion, expected an ISO 639 code such as en")
            }
            self = .speaksLanguage(Locale.Language(identifier: value.language))
        case .not(let value):
            self = .not(try .init(value.criterion))
        case .all(let value):
            self = .all(try value.criteria.map { try .init($0) })
        case .any(let value):
            self = .any(try value.criteria.map { try .init($0) })
        }
    }
}
