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

    private struct InstalledDevice {
        let store: StudyBundleStore
        let journal: EventDeliveryJournal
        let component: UUID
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

    private static func checkAccountReplacement(
        _ device: InstalledDevice,
        task: Components.Schemas.ParticipantTaskOccurrence,
        study: UUID,
        language: LanguageTag,
        root: URL
    ) async throws {
        let original = device.journal.scope
        let replacement = DeliveryScope(backend: original.backend, issuer: original.issuer, subject: "other-participant")
        #expect(throws: ParticipantTaskRuntime.Failure.invalidAccount) {
            try ParticipantTaskRuntime(store: device.store, journal: device.journal, scope: replacement)
        }
        let accountDirectory = root.appending(component: "first", directoryHint: .isDirectory)
        let replacementJournal = try EventDeliveryJournal(
            url: accountDirectory.appending(component: "replacement.sqlite"), scope: replacement, mode: .createNew
        )
        let replacementRuntime = try ParticipantTaskRuntime(store: device.store, journal: replacementJournal, scope: replacement)
        await #expect(throws: ParticipantTaskRuntime.Failure.questionnaireNotInstalled) {
            try await replacementRuntime.open(task, study: study, language: language, at: task.opensAt)
        }
        let enrollment = try #require(UUID(uuidString: task.enrollmentId))
        #expect(try await replacementRuntime.resume(taskID: task.id, enrollment: enrollment, study: study) == nil)
        await replacementJournal.close()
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

    @Test
    func independentDevicesOpenTheSameOccurrenceFromAccountScopedCaches() async throws {
        let fixture = StudyBundleStoreTests()
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let issuer = try #require(URL(string: "https://identity.example.test"))
        let account = StudyBundleStore.Account(issuer: issuer, subject: "participant")
        let scope = DeliveryScope(backend: "https://trove.example.test", issuer: issuer.absoluteString, subject: account.subject)
        let bytes = try fixture.archive(revision: 1, format: .multilingual)
        let expected = fixture.questionnaireBytes()
        let acknowledgment = try StudyBundleStore.Acknowledgment(studyID: fixture.studyID, revision: 1, bundleSHA256: Self.digest(bytes))
        let deployment = UUID()

        func installDevice(_ name: String) async throws -> InstalledDevice {
            let directory = root.appending(component: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let cache = directory.appending(component: "publications", directoryHint: .isDirectory)
            let installer = StudyBundleStore(root: cache, deploymentNamespace: deployment) { _, _ in bytes }
            let publication = try await installer.install(for: account, acknowledgment: acknowledgment)
            let component = try #require(publication.studyDefinition.components.first)
            let journal = try EventDeliveryJournal(url: directory.appending(component: "tasks.sqlite"), scope: scope, mode: .createNew)
            let offline = StudyBundleStore(root: cache, deploymentNamespace: deployment) { _, _ in throw UnexpectedDownload.offline }
            return InstalledDevice(store: offline, journal: journal, component: component.id)
        }

        let firstDevice = try await installDevice("first")
        let secondDevice = try await installDevice("second")
        #expect(firstDevice.component == secondDevice.component)
        let task = Self.assignment(component: firstDevice.component, acknowledgment: acknowledgment, digest: Self.digest(expected))
        let firstRuntime = try ParticipantTaskRuntime(store: firstDevice.store, journal: firstDevice.journal, scope: scope)
        let secondRuntime = try ParticipantTaskRuntime(store: secondDevice.store, journal: secondDevice.journal, scope: scope)
        let spanish = try #require(LanguageTag(rawValue: "es-ES"))
        let french = try #require(LanguageTag(rawValue: "fr-FR"))
        let first = try await firstRuntime.open(task, study: fixture.studyID, language: spanish, at: task.opensAt)
        let second = try await secondRuntime.open(task, study: fixture.studyID, language: french, at: task.opensAt)

        #expect(first.session.assignment == task && second.session.assignment == task)
        #expect(first.questionnaire == expected && second.questionnaire == expected)
        #expect(first.session.id != second.session.id)
        #expect(first.session.language == spanish && second.session.language == french)
        for session in [first.session, second.session] {
            #expect(session.confirmation.path.taskId == task.id)
            #expect(session.confirmation.headers.ifMatch == "\"\(task.version)\"")
        }
        try await Self.checkAccountReplacement(firstDevice, task: task, study: fixture.studyID, language: spanish, root: root)
        let enrollment = try #require(UUID(uuidString: task.enrollmentId))
        for (runtime, initial) in [(firstRuntime, first), (secondRuntime, second)] {
            let retained = try #require(try await runtime.resume(taskID: task.id, enrollment: enrollment, study: fixture.studyID))
            #expect(retained.session == initial.session && retained.questionnaire == expected)
        }
        await secondDevice.journal.close()
        await firstDevice.journal.close()
    }
}
