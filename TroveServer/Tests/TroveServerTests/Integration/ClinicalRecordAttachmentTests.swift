// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIClient
@testable import TroveServer
import VaporTesting


struct ClinicalRecordAttachmentTests {
    private static let exportGroups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    @Test(arguments: [false, true])
    func recordWithSeveralAttachmentsArrivesCompleteAndByteIdentical(compressed: Bool) async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()) { app, token in
            let (fixture, grants) = try await Self.admitted(on: app, token: token, compressed: compressed)
            #expect(fixture.attachments.count == 3 && grants.count == 4)
            let sql = try #require(app.db as? any SQLDatabase)
            let retained = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM clinical_recording_attachments").first())
            // The record's resource is a verified upload as well.
            #expect(try retained.decode(column: "count", as: Int.self) == 4)
            let study = fixture.source.studyIDs[0]
            let reader = try await StudyRecordingFixture.readerToken()
            let client = try RecordingTransferHTTPTests.client(app, token: reader)
            let page = try await client.getStudyData(.init(path: .init(studyId: study.uuidString))).ok.body.json
            let resources = try StudyDataFixture.resources(#require(page.records.first))
            let documents = resources.filter { $0["resourceType"] as? String == "DocumentReference" }
            #expect(documents.count == 4)
            // The record's resource and every file download byte for byte from the study view.
            for attachment in [fixture.resource] + fixture.attachments {
                let declaration = attachment.recording.declaration
                let grant = try #require(grants[declaration.outputFullUrl])
                let location = StudyRecordingLocation.path(studyID: study, grantID: grant, versions: .current)
                let document = try #require(documents.first { Self.attachment(of: $0)["url"] as? String == location })
                let derived = Self.attachment(of: document)
                if declaration.outputFullUrl != fixture.primary {
                    // The view links the file to its record's document by the document's view address.
                    let relation = try #require((document["relatesTo"] as? [[String: Any]])?.first)
                    let target = try #require((relation["target"] as? [String: Any])?["reference"] as? String)
                    #expect(relation["code"] as? String == "appends")
                    #expect(documents.contains { $0["id"] as? String == target.replacingOccurrences(of: "urn:uuid:", with: "") })
                }
                let response = try await client.getStudyRecording(.init(path: .init(studyId: study.uuidString, grantId: grant.uuidString))).ok
                #expect(response.headers.xRecordingContentType == attachment.contentType)
                let bytes = try await Data(collecting: response.body.binary, upTo: 1024 * 1024)
                #expect(bytes == attachment.bytes)
                #expect(ArtifactStore.digest(bytes) == declaration.content.sourceSHA256)
                #expect(Data(Insecure.SHA1.hash(data: bytes)).base64EncodedString() == derived["hash"] as? String)
                #expect(derived["size"] as? Int == attachment.bytes.count && derived["contentType"] as? String == attachment.contentType)
            }
            #expect(try await StudyRecordingFixture.disclosureCount(on: app) == 4)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"))
    func recordWithAttachmentsPassesThePinnedFullValidator() async throws {
        try #require(Environment.get("TROVE_TEST_POSTGRES_PORT") != nil)
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        let port = try #require(Environment.get("TROVE_TEST_S3_PORT").flatMap(Int.init))
        try #require((1024...65535).contains(port))
        let configuration = S3ObjectStorageConfiguration(
            endpoint: "http://127.0.0.1:\(port)",
            accessKeyId: "trove_test",
            secretAccessKey: "trove_test",
            bucket: "trove-attachments-\(UUID().uuidString.lowercased())",
            region: "us-east-1"
        )
        try await TestApp.withS3Storage(configuration: configuration) { storage in
            try await storage.ensureBucketExists()
            try await TestApp.withApp(token: .participant(subject: "test-participant"), storageProvider: storage) { app, token in
                let database = try #require(app.db as? any SQLDatabase)
                try #require(database.dialect.name == "postgresql")
                let (fixture, grants) = try await Self.admitted(on: app, token: token, compressed: true)
                let study = fixture.source.studyIDs[0]
                let reader = try await StudyRecordingFixture.readerToken()
                let client = try RecordingTransferHTTPTests.client(app, token: reader)
                try #require(fixture.attachments.count == 3 && grants.count == 4)
                #expect(try await storage.keys(prefix: "artifacts/recordings/").count == 4)
                for attachment in [fixture.resource] + fixture.attachments {
                    let grant = try #require(grants[attachment.recording.declaration.outputFullUrl])
                    let response = try await client.getStudyRecording(.init(path: .init(studyId: study.uuidString, grantId: grant.uuidString))).ok
                    let bytes = try await Data(collecting: response.body.binary, upTo: 1024 * 1024)
                    #expect(bytes == attachment.bytes)
                }
            }
        }
    }

    @Test
    func recordWithTheMostFilesIsAdmittedWithItsResourceAndEveryFile() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()) { app, token in
            let source = try await ClinicalAttachmentFixture.source(on: app)
            let fixture = try ClinicalAttachmentFixture.make(source: source, name: "clinical-record-attachments-limit")
            #expect(fixture.attachments.count == 128)
            let result = try await fixture.submit(on: app, token: token)
            guard case .EventReceipt = result else {
                Issue.record("A record with 128 files and its resource was not admitted")
                return
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let retained = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM clinical_recording_attachments").first())
            #expect(try retained.decode(column: "count", as: Int.self) == 129)
            #expect(try await fixture.grants(study: source.studyIDs[0], on: app).count == 129)
        }
    }

    @Test(arguments: ["missing", "missing-resource", "inline-resource", "altered", "altered-resource", "resource-as-file", "foreign-path"])
    func incompleteOrAlteredRecordIsRefusedAndNothingIsRetained(reason: String) async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()) { app, token in
            let source = try await ClinicalAttachmentFixture.source(on: app)
            let alterations: [String: ClinicalAttachmentFixture.Alteration] = [
                "altered": .files, "altered-resource": .resource, "resource-as-file": .resourceDeclaredAsFile
            ]
            let made = try ClinicalAttachmentFixture.make(source: source, alter: alterations[reason])
            let fixture = reason == "inline-resource" ? try made.inliningResource() : made
            let result = try await fixture.submit(on: app, token: token) { bindings in
                switch reason {
                case "missing": Array(bindings.dropFirst())
                case "missing-resource", "inline-resource": Array(bindings.dropLast())
                case "foreign-path": ([bindings[1], bindings[0]] + bindings.dropFirst(2)).enumerated().map { index, binding in
                    .init(attachmentPath: bindings[index].attachmentPath, transferId: binding.transferId, artifactId: binding.artifactId)
                }
                default: bindings
                }
            }
            guard case .ProblemDetails(let problem) = result else {
                Issue.record("An incomplete clinical record was admitted")
                return
            }
            #expect((400..<500).contains(problem.status))
            let sql = try #require(app.db as? any SQLDatabase)
            for table in ["clinical_events", "clinical_recording_attachments", "study_data_grants"] {
                let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM \(ident: table)").first())
                #expect(try row.decode(column: "count", as: Int.self) == 0)
            }
            let retained = try #require(try await sql.raw("""
                SELECT COUNT(*) AS count FROM stored_artifacts WHERE state = 'retained' AND purpose = 'recording'
                """)
                .first())
            #expect(try retained.decode(column: "count", as: Int.self) == 0)
        }
    }

    @Test(arguments: ["participant", "no-capability", "foreign-study", "withdrawn", "retracted"])
    func attachmentIsDisclosedOnlyUnderTheRecordsStudyAuthority(reason: String) async throws {
        let storage = RecordingDownloadStorage()
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"), storageProvider: storage, validator: ClinicalEventBatchTests.validator()
        ) { app, token in
            let (fixture, grants) = try await Self.admitted(on: app, token: token)
            if reason == "withdrawn" { try await fixture.withdraw(on: app) }
            if reason == "retracted" { try await fixture.retract(on: app) }
            let groups = reason == "no-capability" ? ["/Test Group/admin"] : ["/Test Group/researcher", "/Test Group/data-reader"]
            let reader = try await reason == "participant" ? token : StudyRecordingFixture.readerToken(groups: groups)
            let study = fixture.source.studyIDs[reason == "foreign-study" ? 1 : 0]
            await storage.reset()
            for attachment in fixture.attachments {
                let grant = try #require(grants[attachment.recording.declaration.outputFullUrl])
                for versions in [StudyDataQuery.Versions.current, .history] {
                    let location = StudyRecordingLocation.path(studyID: study, grantID: grant, versions: versions)
                    try await app.test(.GET, location, beforeRequest: { $0.bearerAuth(reader) }) {
                        #expect($0.status.code == (["participant", "no-capability"].contains(reason) ? 403 : 404))
                    }
                }
            }
            #expect(await storage.reads == 0)
            #expect(try await StudyRecordingFixture.disclosureCount(on: app) == 0)
        }
    }

    @Test
    func frozenExportLinksEveryAttachmentAndReplaysIdenticalBytes() async throws {
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"),
            validator: ClinicalEventBatchTests.validator(),
            grantorAuthority: FrozenStudyExportTests.live
        ) { app, token in
            let (fixture, grants) = try await Self.admitted(on: app, token: token, compressed: true)
            let study = fixture.source.studyIDs[0]
            // A file left out of a record is an omission in the same export.
            let omission = Self.omittedFile(fixture.source)
            #expect(try await CollectionOmissionTests.submit([omission], fixture: fixture.source, on: app).map(\.status) == [nil])
            let reader = try await StudyRecordingFixture.readerToken(groups: Self.exportGroups)
            let created = try await FrozenStudyExportTests.create(
                study: study,
                request: UUID(),
                app: app,
                bearer: reader,
                scope: .init(tasksAndQuestionnaires: false, allMeasurements: false, clinicalDocuments: true)
            )
            try #require(created.status == .ok)
            let manifest = try FrozenStudyExportTests.manifest(created)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(manifest.id)"
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: reader)
            let documents = try TarArchiveFixture.extract(export.data).entries
                .filter { $0.path.hasPrefix("data/") && $0.path.hasSuffix(".ndjson") }
                .flatMap { $0.bytes.split(separator: 0x0A) }
                .compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
                .filter { $0["resourceType"] as? String == "DocumentReference" }
            #expect(documents.count == 4)
            for attachment in fixture.attachments {
                let grant = try #require(grants[attachment.recording.declaration.outputFullUrl])
                let location = StudyRecordingLocation.path(studyID: study, grantID: grant, versions: .current)
                let document = try #require(documents.first { Self.attachment(of: $0)["url"] as? String == location })
                #expect(Self.attachment(of: document)["hash"] as? String == Data(Insecure.SHA1.hash(data: attachment.bytes)).base64EncodedString())
                try await app.test(.GET, location, beforeRequest: { $0.bearerAuth(reader) }) { response in
                    #expect(response.status == .ok && Data(response.body.readableBytesView) == attachment.bytes)
                }
            }
            let replay = try await FrozenTaskExportTests.execute(path, app: app, bearer: reader)
            #expect(replay.manifest == export.manifest && replay.data == export.data)
        }
    }

    @Test
    func fileLeftOutOfARecordIsAcceptedOnlyAsANamedOmissionOfThatRecord() async throws {
        try await TestApp.withApp { app, _ in
            let source = try await ClinicalAttachmentFixture.source(on: app)
            let start = Date().addingTimeInterval(-60)
            func omission(
                _ code: String, _ location: String, kind: Components.Schemas.CollectionOmissionKind = .fieldsOmitted
            ) -> Components.Schemas.CollectionOmission {
                var value = CollectionOmissionTests.omission(
                    source: source.source,
                    consents: [source.consentIDs[0]],
                    start: start,
                    profile: CollectionObservationProfile.clinicalDocument.rawValue,
                    sourceType: ClinicalAttachmentFixture.clinicalType,
                    reasons: [.init(code: code, location: location)],
                    kind: kind
                )
                value.record.effectiveEnd = start.addingTimeInterval(5)
                return CollectionOmissionTests.identified(value, source: source.source)
            }
            let file = "HKAttachment[\(UUID().uuidString.lowercased())]"
            let tooLarge = "mobile-input.recording-payload-too-large", empty = "mobile-input.empty-recording-series"
            let accepted = [omission(tooLarge, file), omission(empty, file), omission("mobile-omission.unmodeled-metadata", "HKAttachment.metadata")]
            let rejected = [
                omission(tooLarge, "HKAttachment[not-an-identifier]"),
                omission(tooLarge, "HKAttachment[\(UUID().uuidString)]"),
                omission(tooLarge, "HKSample"),
                omission(tooLarge, file, kind: .recordRefused)
            ]
            // An omission names up to 128 files of a record and one more reason.
            let most = Self.omittedFiles(128, of: omission(tooLarge, file), source: source)
            let tooMany = Self.omittedFiles(129, of: omission(tooLarge, file), source: source)
            let results = try await CollectionOmissionTests.submit(rejected + [tooMany] + accepted + [most], fixture: source, on: app)
            #expect(results.map(\.status) == [400, 400, 400, 403, 400, nil, nil, nil, nil])
            #expect(try await CollectionOmissionTests.count("collection_omissions", on: app) == 4)
            #expect(try await CollectionOmissionTests.count("collection_omission_reasons", on: app) == 132)
        }
    }
}


extension ClinicalRecordAttachmentTests {
    private static func admitted(
        on app: Application, token: String?, compressed: Bool = false
    ) async throws -> (fixture: ClinicalAttachmentFixture, grants: [String: UUID]) {
        let source = try await ClinicalAttachmentFixture.source(on: app)
        let fixture = try ClinicalAttachmentFixture.make(source: source, compressed: compressed)
        let result = try await fixture.submit(on: app, token: token)
        if case .ProblemDetails(let problem) = result {
            Issue.record("Clinical attachment admission failed: status=\(problem.status), detail=\(problem.detail ?? "none")")
        }
        guard case .EventReceipt = result else { throw ServerError.unexpectedError }
        return (fixture, try await fixture.grants(study: source.studyIDs[0], on: app))
    }

    private static func omittedFile(_ source: ClinicalEventStoreTests.Fixture) -> Components.Schemas.CollectionOmission {
        var omission = CollectionOmissionTests.omission(
            source: source.source,
            consents: [source.consentIDs[0]],
            start: Date().addingTimeInterval(-60),
            profile: CollectionObservationProfile.clinicalDocument.rawValue,
            sourceType: ClinicalAttachmentFixture.clinicalType,
            reasons: [.init(code: "mobile-input.recording-payload-too-large", location: "HKAttachment[\(UUID().uuidString.lowercased())]")],
            kind: .fieldsOmitted
        )
        omission.record.effectiveEnd = omission.record.effectiveStart.addingTimeInterval(5)
        return CollectionOmissionTests.identified(omission, source: source.source)
    }

    /// `omission` naming `count` files left out of the record, and the files' withheld metadata.
    private static func omittedFiles(
        _ count: Int, of omission: Components.Schemas.CollectionOmission, source: ClinicalEventStoreTests.Fixture
    ) -> Components.Schemas.CollectionOmission {
        var value = omission
        let code = "mobile-input.recording-payload-too-large"
        value.record.reasons = (0..<count).map { _ in .init(code: code, location: "HKAttachment[\(UUID().uuidString.lowercased())]") }
            + [.init(code: "mobile-omission.unmodeled-metadata", location: "HKAttachment.metadata")]
        return CollectionOmissionTests.identified(value, source: source.source)
    }

    private static func attachment(of document: [String: Any]) -> [String: Any] {
        (document["content"] as? [[String: Any]])?.first?["attachment"] as? [String: Any] ?? [:]
    }
}
