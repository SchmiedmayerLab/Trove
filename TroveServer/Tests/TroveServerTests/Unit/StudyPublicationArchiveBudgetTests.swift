//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if TROVE_TEST_PARTICIPANT_ARCHIVE
import Fluent
import Foundation
import GroveLocalization
import Testing
import TroveAPIServer
import TroveParticipant
@testable import TroveServer
import ZIPFoundation


struct StudyPublicationArchiveBudgetTests {
    @Test("The participant cache opens a server archive at the expanded limit")
    func publicationArchiveBudgetRoundTrip() async throws {
        let study = try makeStudy()
        let studyID = try study.requireId()

        func publish(explanationBytes: Int) throws -> StudyBundleService.Publication {
            var details = study.details.source
            details.explanationText = String(repeating: "x", count: explanationBytes)
            study.details = StudyDetailData(sourceLanguage: study.details.sourceLanguage, source: details)
            return try StudyBundleService().preparePublication(from: study, revision: 1)
        }

        func expandedBytes(_ bundle: Data) throws -> Int {
            try Archive(data: bundle, accessMode: .read).reduce(0) { $0 + Int($1.uncompressedSize) }
        }

        // The explanation is written to definition.json. The policy and questionnaire both consume part of the same budget.
        let baseline = try expandedBytes(publish(explanationBytes: 1).bundle)
        let explanationBytes = PublicationArchiveBudget.maximumExpandedBytes - baseline + 1
        let publication = try publish(explanationBytes: explanationBytes)
        #expect(try expandedBytes(publication.bundle) == PublicationArchiveBudget.maximumExpandedBytes)
        #expect(publication.bundle.count < PublicationArchiveBudget.maximumZIPBytes)

        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = publication.bundle
        let account = StudyBundleStore.Account(issuer: try #require(URL(string: "https://identity.example.test")), subject: "participant")
        let acknowledgment = try StudyBundleStore.Acknowledgment(
            studyID: studyID, revision: 1, bundleSHA256: ArtifactStore.digest(bytes)
        )
        let store = StudyBundleStore(root: root, deploymentNamespace: UUID()) { _, _ in bytes }
        let installed = try await store.install(for: account, acknowledgment: acknowledgment)
        let savedZIP = installed.bundleUrl.deletingLastPathComponent().appending(component: "bundle.zip")
        #expect(try Data(contentsOf: savedZIP) == bytes)

        #expect {
            try publish(explanationBytes: explanationBytes + 1)
        } throws: {
            guard let error = $0 as? ServerError else {
                return false
            }
            return error.status == .contentTooLarge && error.title == "Study Archive Limit Exceeded"
        }
    }

    private func makeStudy() throws -> Study {
        let language = try #require(LanguageTag(rawValue: "en"))
        let studyID = UUID()
        let study = Study(
            groupId: UUID(),
            locales: [.enUS],
            icon: "heart",
            details: StudyDetailData(sourceLanguage: language, source: StudyDetailContent(title: "Synthetic Study")),
            id: studyID
        )
        let componentID = UUID()
        let questionnaire = QuestionnaireContent(questionnaire: """
            {
              "resourceType":"Questionnaire", "id":"\(componentID)", "status":"active",
              "language":"en-US", "title":"Synthetic",
              "item":[{"linkId":"answer","type":"integer","text":"Synthetic"}]
            }
            """)
        let component = Component(studyId: studyID, data: .questionnaire(questionnaire), name: "Synthetic", id: componentID)
        component.$schedules.value = []
        study.$components.value = [component]
        return study
    }
}
#endif
