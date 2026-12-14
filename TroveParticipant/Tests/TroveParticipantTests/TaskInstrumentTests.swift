// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import Testing
import TroveAPIClient
import TroveAPITypes
import TroveParticipant


struct TaskInstrumentTests {
    private enum UnexpectedDownload: Error {
        case offline
    }

    private static func checkMismatches(
        _ task: Components.Schemas.ParticipantTaskOccurrence,
        offline: StudyBundleStore,
        account: StudyBundleStore.Account,
        acknowledgment: StudyBundleStore.Acknowledgment
    ) {
        var wrongDigest = task
        wrongDigest.sha256 = digest(Data("different".utf8))
        #expect(throws: StudyBundleStore.TaskInstrumentError.questionnaireMismatch) {
            try offline.taskQuestionnaire(for: wrongDigest, account: account, acknowledgment: acknowledgment)
        }
        var wrongCanonical = task
        wrongCanonical.questionnaireCanonical += "2"
        #expect(throws: StudyBundleStore.TaskInstrumentError.questionnaireMismatch) {
            try offline.taskQuestionnaire(for: wrongCanonical, account: account, acknowledgment: acknowledgment)
        }
        var wrongRevision = task
        wrongRevision.revision += 1
        #expect(throws: StudyBundleStore.TaskInstrumentError.assignmentRevisionMismatch) {
            try offline.taskQuestionnaire(for: wrongRevision, account: account, acknowledgment: acknowledgment)
        }
    }

    private static func assignment(
        component: UUID,
        acknowledgment: StudyBundleStore.Acknowledgment,
        digest: String
    ) -> Components.Schemas.ParticipantTaskOccurrence {
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        return .init(
            id: String(repeating: "1", count: 64),
            enrollmentId: UUID().uuidString,
            publicationId: UUID().uuidString,
            revision: Int(acknowledgment.revision),
            artifactId: UUID().uuidString,
            bundleSha256: acknowledgment.bundleSHA256,
            componentId: component.uuidString,
            scheduleId: UUID().uuidString,
            sha256: digest,
            questionnaireCanonical: "https://study.example.test/Questionnaire/check-in|1",
            language: "es-ES",
            administrationLanguages: ["es-ES", "fr-FR"],
            opensAt: moment,
            dueAt: moment,
            timeZone: "UTC",
            notification: false,
            state: .assigned,
            version: 1,
            assignedAt: moment,
            resultReferences: []
        )
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkSessionRecovery(
        _ task: Components.Schemas.ParticipantTaskOccurrence,
        study: UUID,
        store: StudyBundleStore,
        root: URL,
        account: StudyBundleStore.Account
    ) async throws {
        let scope = DeliveryScope(backend: "https://trove.example.test", issuer: account.issuer.absoluteString, subject: account.subject)
        let directory = root.appending(component: "journal", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = directory.appending(component: "tasks.sqlite")
        let journal = try EventDeliveryJournal(url: url, scope: scope, mode: .createNew)
        let runtime = try ParticipantTaskRuntime(store: store, journal: journal, scope: scope)
        let french = try #require(LanguageTag(rawValue: "fr-FR"))
        let spanish = try #require(LanguageTag(rawValue: "es-ES"))
        let initial = try await runtime.open(task, study: study, language: french, at: task.opensAt)
        #expect(initial.session.language == french)
        await journal.close()

        let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
        let restored = try ParticipantTaskRuntime(store: store, journal: reopened, scope: scope)
        var latest = task
        latest.version += 1
        latest.bundleSha256 = String(repeating: "0", count: 64)
        let resumed = try await restored.open(latest, study: study, language: spanish, at: task.opensAt.addingTimeInterval(60))
        #expect(resumed.session == initial.session && resumed.questionnaire == initial.questionnaire)
        let enrollment = try #require(UUID(uuidString: task.enrollmentId))
        _ = try await reopened.stopCollection(for: enrollment)
        await #expect(throws: DeliveryJournalError.sourceRevoked) {
            try await restored.resume(taskID: task.id, enrollment: enrollment, study: study)
        }
        await reopened.close()
    }

    @Test
    func usesTheAssignmentDigestAndReturnsOriginalMultilingualBytesOffline() async throws {
        let fixture = StudyBundleStoreTests()
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = StudyBundleStore.Account(issuer: try #require(URL(string: "https://identity.example.test")), subject: "participant")
        let deployment = UUID()
        let bytes = try fixture.archive(revision: 1, format: .multilingual)
        let acknowledgment = try StudyBundleStore.Acknowledgment(studyID: fixture.studyID, revision: 1, bundleSHA256: Self.digest(bytes))
        let installer = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }
        let bundle = try await installer.install(for: account, acknowledgment: acknowledgment)
        let component = try #require(bundle.studyDefinition.components.first)
        let expected = fixture.questionnaireBytes()
        let task = Self.assignment(component: component.id, acknowledgment: acknowledgment, digest: Self.digest(expected))
        let offline = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in throw UnexpectedDownload.offline }

        #expect(try offline.taskQuestionnaire(for: task, account: account, acknowledgment: acknowledgment) == expected)
        let otherAccount = StudyBundleStore.Account(issuer: account.issuer, subject: "other")
        #expect(try offline.taskQuestionnaire(for: task, account: otherAccount, acknowledgment: acknowledgment) == nil)
        Self.checkMismatches(task, offline: offline, account: account, acknowledgment: acknowledgment)
        try await Self.checkSessionRecovery(task, study: fixture.studyID, store: offline, root: root, account: account)
    }
}
