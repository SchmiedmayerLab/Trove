// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveStudyDefinition
import ModelsR4
import TroveAPITypes


extension StudyBundleStore {
    public enum TaskInstrumentError: Error, Equatable {
        case assignmentRevisionMismatch
        case questionnaireUnavailable
        case questionnaireMismatch
    }

    private static func instrumentComponent(
        for occurrence: Components.Schemas.ParticipantTaskOccurrence, acknowledgment: Acknowledgment
    ) throws -> UUID {
        guard UInt(exactly: occurrence.revision) == acknowledgment.revision,
              occurrence.bundleSha256 == acknowledgment.bundleSHA256,
              let componentID = UUID(uuidString: occurrence.componentId) else {
            throw TaskInstrumentError.assignmentRevisionMismatch
        }
        return componentID
    }

    private static func questionnaire(
        for occurrence: Components.Schemas.ParticipantTaskOccurrence, componentID: UUID, in bundle: StudyBundle
    ) throws -> Data {
        guard case .questionnaire(let component)? = bundle.studyDefinition.components.first(where: { $0.id == componentID }),
              let url = bundle.resolve(component.fileRef, in: Locale(identifier: occurrence.language), fallback: nil) else {
            throw TaskInstrumentError.questionnaireUnavailable
        }
        let bytes = try Data(contentsOf: url)
        guard PublicationArchive.sha256(bytes) == occurrence.sha256,
              case .questionnaire(let questionnaire) = try? JSONDecoder().decode(ResourceProxy.self, from: bytes),
              questionnaire.language?.value?.string == occurrence.language,
              let canonicalURL = questionnaire.url?.value?.url.absoluteString,
              let version = questionnaire.version?.value?.string,
              occurrence.questionnaireCanonical == "\(canonicalURL)|\(version)" else {
            throw TaskInstrumentError.questionnaireMismatch
        }
        return bytes
    }

    /// Returns the exact multilingual FHIR bytes of the assignment in an installed revision.
    /// A missing installation returns nil. This method performs no network request.
    public func taskQuestionnaire(
        for occurrence: Components.Schemas.ParticipantTaskOccurrence,
        account: Account,
        acknowledgment: Acknowledgment
    ) throws -> Data? {
        let componentID = try Self.instrumentComponent(for: occurrence, acknowledgment: acknowledgment)
        guard let bundle = try openOffline(for: account, acknowledgment: acknowledgment) else {
            return nil
        }
        return try Self.questionnaire(for: occurrence, componentID: componentID, in: bundle)
    }

    /// Installs the acknowledged revision when absent and reads its exact task instrument.
    public func installTaskQuestionnaire(
        for occurrence: Components.Schemas.ParticipantTaskOccurrence,
        account: Account,
        acknowledgment: Acknowledgment
    ) async throws -> Data {
        let componentID = try Self.instrumentComponent(for: occurrence, acknowledgment: acknowledgment)
        let bundle = try await install(for: account, acknowledgment: acknowledgment)
        return try Self.questionnaire(for: occurrence, componentID: componentID, in: bundle)
    }
}
