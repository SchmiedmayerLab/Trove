//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import GroveLocalization
import JWTKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting
import ZIPFoundation


actor PublicationStorage: BufferedTestObjectStorageProvider {
    enum Operation: Equatable, Sendable {
        case upload(String)
        case download(String)
        case delete(String)
        case list(String)
        case ensureBucket
        case shutdown
    }

    struct Snapshot: Equatable, Sendable {
        let keys: Set<String>
        let operations: [Operation]
    }

    private var objects: [String: Data] = [:]
    private var nextUpload: (@Sendable () async throws -> Void)?
    private var operations: [Operation] = []
    var uploads: [String] {
        operations.compactMap {
            guard case .upload(let key) = $0 else {
                return nil
            }
            return key
        }
    }

    var downloads: [String] {
        operations.compactMap {
            guard case .download(let key) = $0 else {
                return nil
            }
            return key
        }
    }

    func snapshot() -> Snapshot {
        .init(keys: Set(objects.keys), operations: operations)
    }

    func afterNextUpload(_ action: @escaping @Sendable () async throws -> Void) {
        nextUpload = action
    }

    func uploadBuffered(data: Data, key: String, contentType: String) async throws {
        objects[key] = data
        operations.append(.upload(key))
        let action = nextUpload
        nextUpload = nil
        try await action?()
    }

    func downloadBuffered(key: String, maximumBytes: Int = 50 * 1024 * 1024) throws -> Data {
        operations.append(.download(key))
        guard let data = objects[key] else { throw ServerError.notFound("Synthetic object not found") }
        return data
    }

    func ensureBucketExists() { operations.append(.ensureBucket) }
    func delete(key: String) {
        operations.append(.delete(key))
        objects.removeValue(forKey: key)
    }

    func keys(prefix: String) async throws -> [String] {
        operations.append(.list(prefix))
        return objects.keys.filter { $0.hasPrefix(prefix) }
    }

    func shutdown() { operations.append(.shutdown) }
}


struct PublicationSnapshotIntegrationTests {
    @Test(arguments: [true, false])
    func validationReservesAnArchiveOnlyIfTheGrantSurvivesTheValidator(revoke: Bool) async throws {
        let app = try await TestApp.makeApplication()
        let storage = PublicationStorage()
        let studyID = UUID()
        let grantID = UUID()
        let validator = FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            try #require(purpose == .questionnaire)
            let reply = try QuestionnaireWorkerReply.body(for: bytes)
            if revoke {
                try await Self.revokeValidationGrant(grantID, studyID: studyID, on: app)
            }
            return (200, reply)
        })
        do {
            let authority = GrantorAuthorityProvider { actor in
                .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: ["/Test Group/admin"])
            }
            let keys = try await TestApp.configureTesting(app, storageProvider: storage, validator: validator, grantorAuthority: authority)
            let study = try await Self.delegatedValidationStudy(studyID, grantID: grantID, on: app)
            let token = try await TestApp.signToken(
                keys: keys, subject: "grantor", roles: [TestApp.researcherRole], groups: [], clientID: "trove-draft-editor"
            )
            let response = try await app.sendRequest(.POST, "\(apiBasePath)/studies/\(studyID)/draft/validations", beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: grantID.uuidString)
            })
            #expect(response.status == (revoke ? .forbidden : .created))
            let expectedCount = revoke ? 0 : 1
            #expect(try await StoredArtifact.query(on: app.db).count() == expectedCount)
            #expect(await storage.uploads.count == expectedCount)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == expectedCount)
            if !revoke {
                let candidate = try #require(try await StudyPublicationCandidate.query(on: app.db).first())
                let artifact = try #require(try await StoredArtifact.find(candidate.artifactID, on: app.db))
                let bundle = try await storage.download(key: candidate.artifact.key)
                #expect(artifact.state == .ready)
                #expect(artifact.digest == candidate.bundleDigest && candidate.bundleDigest == Self.digest(bundle))
                #expect(artifact.byteCount == candidate.byteCount && candidate.byteCount == bundle.count)
            }
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }

    @Test
    func terminalRevisionCannotOverflowOrUploadAnotherArchive() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: Int.max)
            #expect(try await PublicationWorkflowFixtures.validate(studyID, app: app, token: token).status == .conflict)
            #expect(try await PublishedStudy.query(on: app.db).count() == 1)
            #expect(await storage.uploads.isEmpty)
        }
    }

    @Test
    func deletionDuringValidationUploadCannotLeaveAnAcceptedPublication() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            await storage.afterNextUpload {
                try await app.test(.DELETE, "\(apiBasePath)/studies/\(studyID)", beforeRequest: { request in
                    request.bearerAuth(token)
                    request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
                }) { response in
                    #expect(response.status == .noContent)
                }
            }
            #expect(try await PublicationWorkflowFixtures.validate(studyID, app: app, token: token).status == .notFound)
            #expect(try await Study.find(studyID, on: app.db) == nil)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).filter(\.$state == .retained).count() == 0)
            let store = ArtifactStore(database: app.db, storage: app.grove[ObjectStorageService.self])
            #expect(try await store.cleanup(now: Date().addingTimeInterval(7200)).deleted == 1)
        }
    }

    @Test
    func auditFailureCannotActivatePublication() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            #expect(try await PublicationWorkflowFixtures.validate(study.requireId(), app: app, token: token).status == .internalServerError)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await StoredArtifact.query(on: app.db).count() == 0)
            #expect(await storage.uploads.isEmpty)
            let verificationReads = await storage.downloads
            #expect(verificationReads.isEmpty)
            let participantToken = try await Self.enroll(on: app, studyID: study.requireId())
            try await Self.download(study.requireId(), app: app, token: participantToken) { response in
                #expect(response.status == .notFound)
            }
            #expect(await storage.downloads == verificationReads)
        }
    }

    @Test
    func malformedConsentCannotBePublished() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            study.consent[.enUS] = ConsentContent(title: "Consent", content: "<toggle id=\"agree\" expected-value=\"maybe\">Agree</toggle>")
            try await study.save(on: app.db)
            #expect(try await PublicationWorkflowFixtures.validate(study.requireId(), app: app, token: token).status == .badRequest)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)
            #expect(await storage.uploads.isEmpty)
        }
    }

    @Test
    func publicationRetainsConsentAndArchiveAfterDraftEdit() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await Self.publish(studyID, app: app, token: token, expected: .created)
            let published = try #require(try await PublishedStudy.query(on: app.db).first())
            let key = published.bundleKey
            let original = try await storage.download(key: key)
            #expect(key.contains("/publications/"))
            #expect(published.bundleDigest == Self.digest(original))
            let markdown = try #require(published.consentSnapshot[.enUS])
            #expect(markdown == "---\ntitle: Consent\nversion: 1.0.0\n---\nOriginal reviewed text")
            let archive = try Archive(data: original, accessMode: .read)
            let consentEntry = try #require(archive.first { $0.path.hasSuffix("/Consent+en-US.md") })
            var archivedMarkdown = Data()
            _ = try archive.extract(consentEntry) { archivedMarkdown.append($0) }
            #expect(archivedMarkdown == Data(markdown.utf8))
            let presentation = try ConsentPresentation(published: published, locale: "en-US")
            #expect(presentation.digest == Self.digest(archivedMarkdown))

            study.consent[.enUS] = ConsentContent(title: "Changed", content: "Unpublished text")
            try await study.save(on: app.db)
            let retained = try #require(try await PublishedStudy.find(published.requireId(), on: app.db))
            #expect(retained.consentSnapshot[.enUS] == markdown)
            let participantToken = try await Self.enroll(on: app, studyID: studyID)
            try await Self.download(studyID, app: app, token: participantToken) { response in
                #expect(response.status == .ok)
                #expect(Data(buffer: response.body) == original)
            }
            #expect(try await PublishedStudy.find(published.requireId(), on: app.db)?.bundleKey == key)
        }
    }

    @Test
    func competingPublicationCannotOverwriteAcceptedArchive() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            // Pause validation after upload. An edited draft is validated and published
            // before the first candidate is recorded: deterministic collision, no sleeps.
            await storage.afterNextUpload {
                study.consent[.enUS] = ConsentContent(title: "Second", content: "Winning publication")
                study.draftRevision = UUID()
                try await study.save(on: app.db)
                try await Self.publish(studyID, app: app, token: token, expected: .created)
            }
            #expect(try await PublicationWorkflowFixtures.validate(studyID, app: app, token: token).status == .preconditionFailed)
            #expect(try await PublishedStudy.query(on: app.db).count() == 1)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 1)
            let winner = try #require(try await PublishedStudy.query(on: app.db).first())
            let key = winner.bundleKey
            #expect(winner.consentSnapshot[.enUS] == "---\ntitle: Second\nversion: 1.0.0\n---\nWinning publication")
            let uploads = await storage.uploads
            #expect(uploads.count == 2)
            #expect(Set(uploads).count == 2)
            #expect(uploads.last == key)
            let acceptedBytes = try await storage.download(key: key)
            #expect(winner.bundleDigest == Self.digest(acceptedBytes))
            let participantToken = try await Self.enroll(on: app, studyID: studyID)
            try await Self.download(studyID, app: app, token: participantToken) { response in
                #expect(response.status == .ok)
                #expect(Data(buffer: response.body) == acceptedBytes)
            }
        }
    }

    @Test(arguments: StorageFault.allCases)
    func aPublicationTheStorageDidNotKeepCanBeRepeated(fault: StorageFault) async throws {
        try await PublicationWorkflowFixtures.withApp(storageProvider: ConsentEvidenceStorage(fault: fault)) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            #expect(try await PublicationWorkflowFixtures.validate(studyID, app: app, token: token).status == .serviceUnavailable)
            // The repeat states the same draft revision.
            #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await PublishedStudy.query(on: app.db).count() == 0)

            #expect(try await PublicationWorkflowFixtures.publish(studyID, app: app, token: token).status == .created)
            #expect(try await PublishedStudy.query(on: app.db).count() == 1)
        }
    }

    @Test
    func corruptedPublishedArchiveIsNotDisclosed() async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage) { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await Self.publish(studyID, app: app, token: token, expected: .created)
            let published = try #require(try await PublishedStudy.query(on: app.db).first())
            let key = published.bundleKey
            try await storage.upload(data: Data("corrupted archive".utf8), key: key, contentType: "application/zip")
            let participantToken = try await Self.enroll(on: app, studyID: studyID)
            try await Self.download(studyID, app: app, token: participantToken) { response in
                #expect(response.status == .internalServerError)
                #expect(!response.body.string.contains("corrupted archive"))
            }
        }
    }

    @Test(arguments: ["bundle_key", "bundle_digest", "consent_snapshot", "artifact_id", "collection_policy"])
    func publishedArchiveRequiresCompleteEvidence(column: String) async throws {
        try await PublicationWorkflowFixtures.withApp { app, token in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await Self.publish(studyID, app: app, token: token, expected: .created)
            let published = try #require(try await PublishedStudy.query(on: app.db).first())
            let candidate = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 2, save: false)
            switch column {
            case "bundle_key": candidate.$bundleKey.value = nil
            case "bundle_digest": candidate.$bundleDigest.value = nil
            case "consent_snapshot": candidate.$consentSnapshot.value = nil
            case "collection_policy": candidate.$collectionPolicy.value = nil
            default: candidate.$artifactID.value = nil
            }
            await #expect {
                try await candidate.save(on: app.db)
            } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            let retained = try #require(try await PublishedStudy.find(published.requireId(), on: app.db))
            #expect(retained.bundleKey == published.bundleKey)
            #expect(retained.bundleDigest == published.bundleDigest)
            #expect(retained.artifactID == published.artifactID)
            let participantToken = try await Self.enroll(on: app, studyID: studyID)
            try await Self.download(studyID, app: app, token: participantToken) { response in
                #expect(response.status == .ok)
            }
        }
    }

    @Test
    func unpublishedRevisionDoesNotReadOrphanedObject() async throws {
        let storage = PublicationStorage()
        try await TestApp.withApp(storageProvider: storage) { app, _ in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await storage.upload(data: Data("unaccepted".utf8), key: "studies/\(studyID)/1.zip", contentType: "application/zip")
            let participantToken = try await Self.enroll(on: app, studyID: studyID)
            try await Self.download(studyID, app: app, token: participantToken) { response in
                #expect(response.status == .notFound)
            }
            #expect(await storage.downloads.isEmpty)
        }
    }
}


extension PublicationSnapshotIntegrationTests {
    @Test
    func mismatchedTaskPublicationOrArtifactCannotReadTheBundle() async throws {
        let storage = PublicationStorage()
        try await TestApp.withApp(storageProvider: storage) { app, _ in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            let published = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyID, revision: 1)
            let language = try #require(LanguageTag(rawValue: "en-US"))
            let service = app.grove[PublishedStudyService.self]
            let boundSubject = try StudyDataIdentifiers(studyID: studyID).subject(enrollmentID: UUID())
            let subject = Components.Schemas.TaskSubjectIdentifier(system: boundSubject.system.rawValue, value: boundSubject.value)
            for (publicationID, artifactID) in [(UUID(), published.artifactID), (try published.requireId(), UUID())] {
                let instrument = PublishedStudyService.TaskInstrument(
                    studyID: studyID,
                    publicationID: publicationID,
                    revision: 1,
                    artifactID: artifactID,
                    componentID: UUID(),
                    baseLanguage: language.rawValue,
                    sha256: FHIRValidationClient.digest(Data())
                )
                await #expect {
                    try await service.checkTaskResponse(instrument: instrument, sessionLanguage: language, subject: subject, response: Data())
                } throws: { ($0 as? ServerError)?.status == .internalServerError }
                let oversized = Data(repeating: 0, count: FHIRValidationClient.maximumBytes + 1)
                await #expect {
                    try await service.checkTaskResponse(instrument: instrument, sessionLanguage: language, subject: subject, response: oversized)
                } throws: { ($0 as? ServerError)?.status == .contentTooLarge }
            }
            #expect(await storage.downloads.isEmpty)
        }
    }

    @Test
    func bundleDigestsBindAZeroTaskEnrollmentAndItsOfferToExactArchives() async throws {
        try await PublicationWorkflowFixtures.withApp(storageProvider: PublicationStorage()) { app, researcher in
            let study = try await Self.study(on: app)
            let studyID = try study.requireId()
            try await Self.publish(studyID, app: app, token: researcher, expected: .created)
            let participant = try await Self.enroll(on: app, studyID: studyID)

            study.consent[.enUS] = ConsentContent(title: "Updated consent", content: "Review this revision")
            study.draftRevision = UUID()
            try await study.save(on: app.db)
            try await Self.publish(studyID, app: app, token: researcher, expected: .created)

            let listing = try await app.grove[PublishedStudyRepository.self].listLatestPublicStudies()
            #expect(listing.filter { $0.$study.id == studyID }.map(\.revision) == [2])
            let enrollments = try await Enrollment.query(on: app.db).filter(\.$study.$id == studyID).all()
            let enrollmentID = try #require(enrollments.first).requireId()
            #expect(try await TaskCompletionFixture.count("task_occurrences", on: app) == 0)
            let path = "\(apiBasePath)/participant/enrollments/\(enrollmentID)/revision-offers"
            let response = try await app.sendRequest(.GET, path) { $0.bearerAuth(participant) }
            try #require(response.status == .ok)
            let offer = try TaskCompletionFixture.decode(Components.Schemas.RevisionOffer.self, from: response)
            #expect(offer.currentRevision == 1 && offer.offeredRevision == 2)
            let offeredDigest = try #require(offer.offeredBundleSha256)
            #expect(offer.currentBundleSha256 != offeredDigest)
            for (revision, digest) in [(1, offer.currentBundleSha256), (2, offeredDigest)] {
                let path = "\(apiBasePath)/participant/studies/\(studyID)/\(revision)/bundle"
                let bundle = try await app.sendRequest(.GET, path) { $0.bearerAuth(participant) }
                try #require(bundle.status == .ok)
                #expect(Self.digest(Data(buffer: bundle.body)) == digest)
            }
        }
    }
}


extension PublicationSnapshotIntegrationTests {
    private static func delegatedValidationStudy(_ studyID: UUID, grantID: UUID, on app: Application) async throws -> Study {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId(), id: studyID)
        try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyID)
        try await StudyFixtures.approveAdministrationLanguages(studyID: studyID, on: app.db)
        let grant = DelegationGrant(
            id: grantID,
            studyID: studyID,
            grantor: .init(issuer: TestApp.issuer, subject: "grantor"),
            clientID: "trove-draft-editor",
            preset: .editStudyDraft,
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(600)
        )
        try await app.db.transaction { transaction in
            try await app.grove[StudyRepository.self].lockStudy(id: studyID, on: transaction)
            try await DelegationRepository.create(grant, on: transaction)
        }
        return study
    }

    private static func revokeValidationGrant(_ grantID: UUID, studyID: UUID, on app: Application) async throws {
        try await app.db.transaction { transaction in
            try await app.grove[StudyRepository.self].lockStudy(id: studyID, on: transaction)
            let grant = try #require(try await DelegationRepository.find(id: grantID, studyID: studyID, on: transaction))
            let revoked = try await DelegationRepository.revoke(grant, at: Date(), on: transaction)
            try #require(revoked.revokedAt != nil)
        }
    }

    private static func study(on app: Application) async throws -> Study {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        study.consent[.enUS] = ConsentContent(title: "Consent", content: "Original reviewed text")
        try await study.save(on: app.db)
        return study
    }

    private static func publish(_ id: UUID, app: Application, token: String?, expected: HTTPStatus) async throws {
        #expect(try await PublicationWorkflowFixtures.publish(id, app: app, token: token).status == expected)
    }

    private static func enroll(on app: Application, studyID: UUID) async throws -> String {
        let subject = "publication-participant"
        let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
        try await Enrollment(participantId: participant.requireId(), studyId: studyID, currentRevision: 1).save(on: app.db)
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(keys: keys, subject: subject, roles: [TestApp.participantRole], groups: [])
    }

    private static func download(
        _ id: UUID,
        app: Application,
        token: String,
        verify: @escaping @Sendable (TestingHTTPResponse) async throws -> Void
    ) async throws {
        try await app.test(.GET, "\(apiBasePath)/participant/studies/\(id)/1/bundle", beforeRequest: { $0.bearerAuth(token) }, afterResponse: verify)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
