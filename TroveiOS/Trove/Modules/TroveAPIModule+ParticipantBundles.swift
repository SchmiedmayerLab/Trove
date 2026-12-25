//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveLocalization
import GroveStudyDefinition
import OpenAPIRuntime
import TroveAPIClient
import TroveParticipant


extension TroveAPIModule {
    func participantBundleDownloadStore(for session: KeycloakSessionSnapshot) throws -> StudyBundleStore {
        let client = try requireClient(for: session)
        return try participantBundleCache(for: session) { requested, acknowledged in
            guard requested.issuer == session.issuer, requested.subject == session.subject,
                  let revision = Int(exactly: acknowledged.revision) else { throw ParticipantTaskRuntime.Failure.invalidAccount }
            let response = try await client.getParticipantStudiesStudyIdRevisionBundle(.init(
                path: .init(studyId: acknowledged.studyID.uuidString.lowercased(), revision: revision)
            ))
            let bytes = try await Data(collecting: response.ok.body.applicationZip, upTo: PublicationArchiveBudget.maximumZIPBytes)
            try await self.validateSession(session)
            return bytes
        }
    }

    /// Confirms the exact archive pin and the approved text in the requested locale.
    /// The first submission reopens the retained bytes so an invalid cache cannot be replaced underneath a signed review.
    func verifyOfferedConsent(
        _ selection: RevisionOfferModel.Selection,
        presentation: Components.Schemas.ConsentPresentationResponse,
        downloadIfMissing: Bool
    ) async throws {
        let session = selection.session
        let pin = try StudyBundleStore.Acknowledgment(
            studyID: selection.studyID, revision: UInt(selection.revision), bundleSHA256: selection.bundleSHA256
        )
        let account = StudyBundleStore.Account(issuer: session.issuer, subject: session.subject)
        if downloadIfMissing {
            // Installing the bundle creates files under the account directory. Initialize the journal
            // first so a missing database in an existing directory still fails closed.
            try await withParticipantJournal(for: session) { _, _, _ in }
        }
        let store = try participantBundleDownloadStore(for: session)
        let bundle: StudyBundle?
        do {
            if downloadIfMissing {
                bundle = try await store.install(for: account, acknowledgment: pin)
            } else {
                bundle = try store.openOffline(for: account, acknowledgment: pin)
            }
        } catch is StudyBundleStore.StoreError {
            throw ConsentFailure.invalidPresentation
        }
        try validateSession(session)
        let locale = presentation.presentation.locale
        guard let bundle, let reference = bundle.studyDefinition.metadata.consentFileRef else {
            throw ConsentFailure.invalidPresentation
        }
        let resource = LocalizedFileResource("\(reference.filename).\(reference.fileExtension)", locale: Locale(identifier: locale))
        let directory = bundle.bundleUrl.appending(component: reference.category.rawValue, directoryHint: .isDirectory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let archived = LocalizedFileResolution.selectCandidatesIgnoringLocalization(matching: resource, from: files)
        guard let file = archived.first(where: { $0.localization.description == locale }),
              let bytes = try? Data(contentsOf: file.url), bytes == Data(presentation.markdown.utf8) else {
            throw ConsentFailure.invalidPresentation
        }
    }
}
