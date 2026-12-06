//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveStudyDefinition
import Testing
import TroveAPITypes
import TroveParticipant
import ZIPFoundation


struct StudyBundleStoreTests {
    private struct UnexpectedDownload: Error {}

    private actor DownloadBarrier {
        private var waiting: CheckedContinuation<Void, Never>?

        func arrive() async {
            if let waiting {
                self.waiting = nil
                waiting.resume()
            } else {
                await withCheckedContinuation { waiting = $0 }
            }
        }
    }

    private let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    private let deployment = UUID()
    let studyID = UUID(uuid: (0x6c, 0x2b, 0x1f, 0x0e, 0x6e, 0x8b, 0x4c, 0x33, 0x9d, 0x0b, 0x0d, 0x4c, 0x49, 0xa5, 0x0a, 0x11))
    let resourceName = "resources/synthetic.txt"

    @Test
    func opensExactOldAndNewRevisionsOfflineForTheSameAccount() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try account()
        // The same subject from a different issuer is a different account.
        let otherAccount = try self.account(issuer: "https://other.example.test")
        let otherSubject = try self.account(subject: "another-participant")
        let first = try archive(revision: 1)
        let second = try archive(revision: 2)
        let firstAck = try acknowledgment(revision: 1, bytes: first)
        let secondAck = try acknowledgment(revision: 2, bytes: second)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { [first, second] suppliedAccount, suppliedAck in
            #expect(suppliedAccount.issuer == account.issuer)
            #expect(suppliedAccount.subject == account.subject)
            return suppliedAck.revision == 1 ? first : second
        }
        _ = try await store.install(for: account, acknowledgment: firstAck)
        _ = try await store.install(for: account, acknowledgment: secondAck)

        let offline = offlineStore()
        let otherDeployment = offlineStore(deployment: UUID())
        #expect(try otherDeployment.openOffline(for: account, acknowledgment: firstAck) == nil)
        let reopened = try offline.openOffline(for: account, acknowledgment: firstAck)
        let oldBundle = try #require(reopened)
        let newBundle = try await offline.install(for: account, acknowledgment: secondAck)
        #expect(oldBundle.id == studyID)
        #expect(oldBundle.studyDefinition.studyRevision == 1)
        #expect(newBundle.studyDefinition.studyRevision == 2)
        #expect(try resource(in: oldBundle) == "Revision 1")
        #expect(try resource(in: newBundle) == "Revision 2")
        #expect(try Data(contentsOf: zip(in: oldBundle)) == first)
        #expect(try Data(contentsOf: zip(in: newBundle)) == second)
        #expect(try offline.openOffline(for: otherAccount, acknowledgment: firstAck) == nil)
        #expect(try offline.openOffline(for: otherSubject, acknowledgment: firstAck) == nil)

        let conflictingAck = try acknowledgment(revision: 1, bytes: second)
        await #expect(throws: StudyBundleStore.StoreError.digestMismatch) {
            try await offline.install(for: account, acknowledgment: conflictingAck)
        }
        #expect(try Data(contentsOf: zip(in: oldBundle)) == first)
    }

    @Test
    func refusesDigestMismatchMalformedZipAndWrongRevisionBeforeInstalling() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try account()
        let validBytes = try archive(revision: 1)
        let corruptBytes = Data(validBytes.dropLast())
        let firstAck = try acknowledgment(revision: 1, bytes: validBytes)
        let corruptAck = try acknowledgment(revision: 1, bytes: corruptBytes)
        let wrongRevision = try acknowledgment(revision: 2, bytes: validBytes)
        let corrupted = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in corruptBytes }
        let valid = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in validBytes }

        await #expect(throws: StudyBundleStore.StoreError.digestMismatch) {
            try await corrupted.install(for: account, acknowledgment: firstAck)
        }
        await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
            try await corrupted.install(for: account, acknowledgment: corruptAck)
        }
        await #expect(throws: StudyBundleStore.StoreError.bundleIdentityMismatch) {
            try await valid.install(for: account, acknowledgment: wrongRevision)
        }
        #expect(try valid.openOffline(for: account, acknowledgment: firstAck) == nil)
        #expect(try valid.openOffline(for: account, acknowledgment: wrongRevision) == nil)
    }

    @Test(arguments: ["../outside.txt", "resources/SYNTHETIC.txt", "resources/synthetic.txt/child", "resources/link"])
    func refusesUnsafeArchiveEntries(path: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1, extraPath: path)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }

        await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
            try await store.install(for: account, acknowledgment: acknowledgment)
        }
        #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
    }

    @Test
    func refusesToOpenAnAlteredLocalBundle() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }
        let installed = try await store.install(for: account, acknowledgment: acknowledgment)

        try Data("Changed locally".utf8).write(to: installed.bundleUrl.appending(path: resourceName))
        #expect(throws: StudyBundleStore.StoreError.invalidStoredBundle) {
            try store.openOffline(for: account, acknowledgment: acknowledgment)
        }
        try Data().write(to: zip(in: installed))
        #expect(throws: StudyBundleStore.StoreError.digestMismatch) {
            try store.openOffline(for: account, acknowledgment: acknowledgment)
        }
    }

    @Test
    func preservesLiteralFilenamesAndEmptyDirectoriesFromASlicedZIP() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folderName = "\u{0301}notes"
        let fileName = "Café 100% #1.txt"
        let original = try archive(revision: 1, extraPath: "resources/\(folderName)/\(fileName)")
        var prefixed = Data([0])
        prefixed.append(original)
        let sliced = prefixed.dropFirst()
        #expect(sliced.startIndex > 0)

        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: original)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in sliced }
        let installed = try await store.install(for: account, acknowledgment: acknowledgment)
        let resources = installed.bundleUrl.appending(component: "resources")
        let namedFile = resources.appending(component: folderName).appending(component: fileName)
        #expect(try String(contentsOf: namedFile, encoding: .utf8) == "definition.json")
        #expect(try Data(contentsOf: zip(in: installed)) == original)

        let empty = resources.appending(component: "empty")
        let emptyWithoutMarker = resources.appending(component: "also empty")
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: emptyWithoutMarker.path).isEmpty)
        #expect(try offlineStore().openOffline(for: account, acknowledgment: acknowledgment) != nil)

        let extra = empty.appending(component: "unexpected.txt")
        try Data().write(to: extra)
        #expect(throws: StudyBundleStore.StoreError.invalidStoredBundle) {
            try store.openOffline(for: account, acknowledgment: acknowledgment)
        }
        try FileManager.default.removeItem(at: extra)
        try FileManager.default.removeItem(at: emptyWithoutMarker)
        #expect(throws: StudyBundleStore.StoreError.invalidStoredBundle) {
            try store.openOffline(for: account, acknowledgment: acknowledgment)
        }
    }

    @Test(arguments: PolicyFixture.allCases)
    func requiresRecognizedCollectionPolicyForTheAcknowledgedRevision(policy: PolicyFixture) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1, policy: policy)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }

        switch policy {
        case .current, .previous, .historicalPublisher, .supportedRoutes:
            _ = try await store.install(for: account, acknowledgment: acknowledgment)
            #expect(try offlineStore().openOffline(for: account, acknowledgment: acknowledgment) != nil)
        case .missing, .unreadable, .unsupportedVersion, .wrongRevision:
            let error: StudyBundleStore.StoreError = policy == .wrongRevision ? .bundleIdentityMismatch : .invalidArchive
            await #expect(throws: error) {
                try await store.install(for: account, acknowledgment: acknowledgment)
            }
            #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
        }
    }

    @Test(arguments: ConsentFixture.allCases)
    func requiresLocalizedConsentWhenReferenced(consent: ConsentFixture) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1, consent: consent)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }

        switch consent {
        case .absent, .available:
            let installed = try await store.install(for: account, acknowledgment: acknowledgment)
            if consent == .available {
                let reference = try #require(installed.studyDefinition.metadata.consentFileRef)
                let text = installed.consentText(for: reference, in: Locale(identifier: "es-US"), fallbackLocale: nil)
                #expect(text == "Consentimiento del estudio")
            }
            #expect(try offlineStore().openOffline(for: account, acknowledgment: acknowledgment) != nil)
        case .missing, .empty, .duplicateLocale:
            await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
                try await store.install(for: account, acknowledgment: acknowledgment)
            }
            #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
        }
    }

    @Test
    func rejectsNonZIPAndEmptyZIPWithMatchingDigests() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyArchive = try Archive(accessMode: .create)
        let emptyZIP = try #require(emptyArchive.data)
        for bytes in [Data("A study description".utf8), emptyZIP] {
            let account = try account()
            let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
            let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }
            await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
                try await store.install(for: account, acknowledgment: acknowledgment)
            }
            #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
        }
    }
}


extension StudyBundleStoreTests {
    @Test
    func rejectsARegularFileAsTheCacheRoot() async throws {
        let file = root.deletingLastPathComponent().appending(component: root.lastPathComponent, directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: file) }
        let contents = Data("Existing file".utf8)
        try contents.write(to: file, options: .withoutOverwriting)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: contents)
        await #expect(throws: StudyBundleStore.StoreError.invalidStoredBundle) {
            try await offlineStore().install(for: account, acknowledgment: acknowledgment)
        }
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test
    func persistsIndependentDeploymentKeysUnderTheSameRoot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let firstNamespace = try #require(UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001"))
        let secondNamespace = UUID()
        let account = try account()
        let first = try archive(revision: 1)
        let second = try archive(revision: 1, extraPath: "resources/second-deployment.txt")
        let firstAck = try acknowledgment(revision: 1, bytes: first)
        let secondAck = try acknowledgment(revision: 1, bytes: second)
        let firstStore = StudyBundleStore(root: root, deploymentNamespace: firstNamespace) { _, _ in first }
        let secondStore = StudyBundleStore(root: root, deploymentNamespace: secondNamespace) { _, _ in second }

        let firstBundle = try await firstStore.install(for: account, acknowledgment: firstAck)
        let secondBundle = try await secondStore.install(for: account, acknowledgment: secondAck)
        let json = """
        {"deploymentNamespace":"aaaaaaaa-0000-0000-0000-000000000001","issuer":"https://identity.example.test","subject":"participant"}
        """
        let accountKey = SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
        let expected = root.appending(path: accountKey).appending(path: studyID.uuidString.lowercased()).appending(path: "1/bundle.zip")
        #expect(zip(in: firstBundle).path == expected.path)
        #expect(zip(in: secondBundle).path != expected.path)
        let firstCached = try #require(try offlineStore(deployment: firstNamespace).openOffline(for: account, acknowledgment: firstAck))
        let secondCached = try #require(try offlineStore(deployment: secondNamespace).openOffline(for: account, acknowledgment: secondAck))
        #expect(try Data(contentsOf: zip(in: firstCached)) == first)
        #expect(try Data(contentsOf: zip(in: secondCached)) == second)
    }

    @Test(arguments: [0, 1])
    func countsGeneratedFilesAgainstExpandedArchiveLimit(offset: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1, expandedSizeOffset: offset)
        #expect(bytes.count < PublicationArchiveBudget.maximumZIPBytes)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }

        if offset == 0 {
            _ = try await store.install(for: account, acknowledgment: acknowledgment)
            #expect(try offlineStore().openOffline(for: account, acknowledgment: acknowledgment) != nil)
        } else {
            await #expect(throws: StudyBundleStore.StoreError.archiveTooLarge) {
                try await store.install(for: account, acknowledgment: acknowledgment)
            }
            #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
        }
    }

    @Test
    func countsEmptyDirectoriesAgainstArchiveEntryLimit() {
        var budget = PublicationArchiveBudget()
        for _ in 0..<PublicationArchiveBudget.maximumEntries {
            let accepted = budget.includeEntry(expandedBytes: 0)
            #expect(accepted)
        }
        let overflow = budget.includeEntry(expandedBytes: 0)
        #expect(!overflow)
    }

    @Test(arguments: ZIPIssue.allCases)
    func requiresConsistentZIPRecordsAndAnExactDeflateStream(issue: ZIPIssue) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try zipWithInvalidRecord(issue)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }
        await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
            try await store.install(for: account, acknowledgment: acknowledgment)
        }
        #expect(try store.openOffline(for: account, acknowledgment: acknowledgment) == nil)
    }
}


extension StudyBundleStoreTests {
    @Test(arguments: [false, true])
    func synchronizedInstallsPreserveTheFirstPublishedRevision(conflicting: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try account()
        let firstBytes = try archive(revision: 1)
        let secondBytes = conflicting ? try archive(revision: 1, extraPath: "resources/alternative.txt") : firstBytes
        let firstAck = try acknowledgment(revision: 1, bytes: firstBytes)
        let secondAck = try acknowledgment(revision: 1, bytes: secondBytes)
        let barrier = DownloadBarrier()
        let firstStore = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in
            await barrier.arrive()
            return firstBytes
        }
        let secondStore = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in
            await barrier.arrive()
            return secondBytes
        }

        let first = Task { try await firstStore.install(for: account, acknowledgment: firstAck) }
        let second = Task { try await secondStore.install(for: account, acknowledgment: secondAck) }
        let results = await (first.result, second.result)
        let offline = offlineStore()
        switch results {
        case let (.success(left), .success(right)):
            #expect(!conflicting)
            #expect(left.bundleUrl == right.bundleUrl)
            let installed = try #require(try offline.openOffline(for: account, acknowledgment: firstAck))
            #expect(try Data(contentsOf: zip(in: installed)) == firstBytes)
        case (.success, .failure(let error)), (.failure(let error), .success):
            #expect(conflicting)
            #expect(error as? StudyBundleStore.StoreError == .digestMismatch)
            let (ack, bytes, rejectedAck) = if case .success = results.0 {
                (firstAck, firstBytes, secondAck)
            } else {
                (secondAck, secondBytes, firstAck)
            }
            let installed = try #require(try offline.openOffline(for: account, acknowledgment: ack))
            let revision = zip(in: installed).deletingLastPathComponent()
            #expect(try Data(contentsOf: zip(in: installed)) == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: revision.deletingLastPathComponent().path) == ["1"])
            #expect(throws: StudyBundleStore.StoreError.digestMismatch) {
                try offline.openOffline(for: account, acknowledgment: rejectedAck)
            }
        case let (.failure(left), .failure(right)):
            Issue.record("Neither install succeeded: \(left), \(right)")
        }
    }
}


extension StudyBundleStoreTests {
    @Test(arguments: [FormatFixture.multilingual, .canonicallyEquivalentNames])
    func opensSpanishAndFrenchOnlyContentWithExactQuestionnaireBytes(format: FormatFixture) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try archive(revision: 1, format: format)
        let account = try account()
        let acknowledgment = try acknowledgment(revision: 1, bytes: bytes)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, _ in bytes }
        _ = try await store.install(for: account, acknowledgment: acknowledgment)

        let bundle = try #require(try offlineStore().openOffline(for: account, acknowledgment: acknowledgment))
        let basename = format == .canonicallyEquivalentNames ? "Cafe\u{0301}" : "check-in"
        let questionnaireFile = bundle.bundleUrl.appending(path: "questionnaire/\(basename)+es-ES.json")
        #expect(try Data(contentsOf: questionnaireFile) == questionnaireBytes())
        if format == .multilingual {
            let policyBytes = try Data(contentsOf: bundle.bundleUrl.appending(path: "collection-policy.json"))
            let policy = try #require(JSONSerialization.jsonObject(with: policyBytes) as? [String: Any])
            let enrollment = try #require(policy["enrollmentPeriod"] as? [String: Any])
            let requirements = try #require(policy["requirements"] as? [[String: Any]])
            let window = try #require(requirements.first?["measurementWindow"] as? [String: Any])
            #expect(enrollment["timeZone"] as? String == "America/Future_City")
            #expect(window["timeZone"] as? String == "America/Future_City")
        }
        #expect(bundle.studyDefinition.components.count == 2)
        for component in bundle.studyDefinition.components {
            switch component {
            case .questionnaire(let component):
                let questionnaire = try #require(bundle.questionnaire(for: component.fileRef))
                #expect(questionnaire.language?.value?.string == "es-ES")
            case .informational(let component):
                let article = try #require(bundle.resolve(component.fileRef, in: Locale(identifier: "fr-FR"), fallback: nil))
                #expect(try String(contentsOf: article, encoding: .utf8) == "# Page de l’étude")
            default:
                Issue.record("Unexpected synthetic component")
            }
        }
    }

    @Test(arguments: FormatFixture.invalid)
    func rejectsInvalidPublicationFormatAndRetainsPreviousRevision(format: FormatFixture) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try account()
        let previous = try archive(revision: 1, policy: .previous)
        let replacement = try archive(revision: 2, format: format)
        let previousAck = try acknowledgment(revision: 1, bytes: previous)
        let replacementAck = try acknowledgment(revision: 2, bytes: replacement)
        let store = StudyBundleStore(root: root, deploymentNamespace: deployment) { _, acknowledgment in
            acknowledgment.revision == 1 ? previous : replacement
        }
        _ = try await store.install(for: account, acknowledgment: previousAck)

        await #expect(throws: StudyBundleStore.StoreError.invalidArchive) {
            try await store.install(for: account, acknowledgment: replacementAck)
        }
        let offline = offlineStore()
        #expect(try offline.openOffline(for: account, acknowledgment: replacementAck) == nil)
        let retained = try #require(try offline.openOffline(for: account, acknowledgment: previousAck))
        #expect(try Data(contentsOf: zip(in: retained)) == previous)
        #expect(try resource(in: retained) == "Revision 1")
    }
}


extension StudyBundleStoreTests {
    private func account(
        issuer: String = "https://identity.example.test",
        subject: String = "participant"
    ) throws -> StudyBundleStore.Account {
        .init(issuer: try #require(URL(string: issuer)), subject: subject)
    }

    private func offlineStore(deployment: UUID? = nil) -> StudyBundleStore {
        StudyBundleStore(root: root, deploymentNamespace: deployment ?? self.deployment) { _, _ in throw UnexpectedDownload() }
    }

    private func acknowledgment(revision: UInt, bytes: Data) throws -> StudyBundleStore.Acknowledgment {
        let sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return try .init(studyID: studyID, revision: revision, bundleSHA256: sha256)
    }

    private func zip(in bundle: StudyBundle) -> URL {
        bundle.bundleUrl.deletingLastPathComponent().appending(component: "bundle.zip")
    }

    private func resource(in bundle: StudyBundle) throws -> String {
        try String(contentsOf: bundle.bundleUrl.appending(path: resourceName), encoding: .utf8)
    }
}
