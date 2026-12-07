// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

#if canImport(HealthKit) && !os(watchOS)

import Crypto
import Foundation
import GroveFHIRContract
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit
import ModelsR4
import Testing
@testable import TroveAPIClient
@testable import TroveHealthKit
import UniformTypeIdentifiers


struct ClinicalAttachmentAcquisitionTests {
    private typealias Fixture = HeartRatePlannerFixture
    private typealias Files = HealthKitAcquisition.ClinicalRecordFiles

    private struct File {
        let identifier = UUID()
        let name: String
        let contentType: UTType
        let bytes: Data
        let creation: Date
    }

    private static let files = [
        File(name: "Visit note.pdf", contentType: .pdf, bytes: pattern(3000, step: 37), creation: Fixture.date(91)),
        File(name: "Scan.png", contentType: .png, bytes: pattern(700, step: 13), creation: Fixture.date(92)),
        File(name: "Summary", contentType: .plainText, bytes: Data("A plain summary.".utf8), creation: Fixture.date(93))
    ]

    private static func pattern(_ count: Int, step: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* step &+ 11) })
    }

    /// Copies `files` the way `HKObject.copyAttachments(from:into:)` does and stages them with `record`'s resource.
    private static func stage(
        _ files: [File], record: HKClinicalRecord, maximumByteCount: Int, corruptFirst: Bool = false
    ) async throws -> Files {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copies = try files.enumerated().map { index, file in
            let url = directory.appendingPathComponent(file.identifier.uuidString.lowercased())
            try (corruptFirst && index == 0 ? file.bytes.dropLast() : file.bytes).write(to: url)
            return Files.Copy(
                identifier: file.identifier,
                url: url,
                byteCount: file.bytes.count,
                sha1: Data(Insecure.SHA1.hash(data: file.bytes)),
                sha256: Data(SHA256.hash(data: file.bytes))
            ) { payload in
                .init(identifier: file.identifier, name: file.name, contentType: file.contentType, creationDate: file.creation, payload: payload)
            }
        }
        let resource = try await HealthKitRecordingFile.clinicalRecordResource(
            record, relativePath: resourcePath(record), maximumByteCount: maximumByteCount
        )
        return try Files(record: record, resource: resource, copies: copies, maximumByteCount: maximumByteCount)
    }

    private static func resourcePath(_ record: HKClinicalRecord) -> String {
        "documents/\(record.uuid.uuidString.lowercased()).json"
    }

    private static func collect(
        _ files: [File],
        maximumByteCount: Int = 4096,
        corruptFirst: Bool = false,
        _ body: (EventDeliveryJournal, HKClinicalRecord, Data?, Result<HealthKitAcquisition.Page, any Error>) async throws -> Void
    ) async throws {
        let type = HKClinicalType(.clinicalNoteRecord)
        let stream = try HealthKitQueryDefinition.Stream(.clinicalDocument, sourceTypeIdentifier: type.identifier)
        let definition = try HealthKitQueryDefinition(stream: stream, kind: .live, start: Fixture.liveStart)
        try await DeliveryFixture.withJournal(query: definition.encoded()) { journal, _ in
            var plan = Fixture.plan(start: 100, end: 150)
            plan.windows[0].requirements[0].profile = stream.profile.rawValue
            plan.windows[0].requirements[0].sourceTypeIdentifier = type.identifier
            plan.windows[0].requirements[0].timeBasis = stream.timeBasis
            _ = try await Fixture.retain([plan], in: journal)
            let sample = try ClinicalDocumentFixture.sample(type: type, start: Fixture.date(110), end: Fixture.date(120))
            let before = try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor
            let acquisition = try HealthKitAcquisition(journal: journal, scope: DeliveryFixture.scope) {}
            let result: Result<HealthKitAcquisition.Page, any Error>
            do {
                result = .success(try await acquisition.collect(
                    localID: DeliveryFixture.epoch,
                    application: .init(name: "Trove Test", bundleIdentifier: "org.trove.test", version: "1"),
                    host: .init(operatingSystemVersion: "27.2")
                ) { _, _ in
                    .init(added: [sample], deletedIDs: [], nextAnchor: QueryAnchor(HKQueryAnchor(fromValue: 1)), readDocument: { selected in
                        let record = try #require(selected as? HKClinicalRecord)
                        return .clinicalRecord(
                            try await Self.stage(files, record: record, maximumByteCount: maximumByteCount, corruptFirst: corruptFirst)
                        )
                    })
                })
            } catch {
                result = .failure(error)
            }
            try await body(journal, sample, before, result)
        }
    }

    private static func documents(_ bytes: Data) throws -> [(url: String, document: DocumentReference)] {
        let graph = try ExchangeGraph(validating: bytes, kind: .active)
        return (graph.bundle.entry ?? []).compactMap { entry in
            guard case .documentReference(let document)? = entry.resource, let url = entry.fullUrl?.value?.url.absoluteString else {
                return nil
            }
            return (url, document)
        }
    }

    /// The record's resource is staged with its exact bytes as a provider-issued FHIR recording of the record's document.
    private static func expectResource(
        _ id: UUID, declaration: Components.Schemas.RecordingTransferDeclaration, record: HKClinicalRecord, in journal: EventDeliveryJournal
    ) async throws {
        #expect(declaration.attachmentPath == resourcePath(record))
        #expect(declaration.format == RegisteredRecordingFormat.providerIssuedFHIRJSON.rawValue)
        #expect(declaration.profile == Profile.healthkitClinicalRecordDocument.value?.url.absoluteString)
        #expect(declaration.content.sourceSHA256 == SHA256.hash(data: ClinicalDocumentFixture.bytes).map { String(format: "%02x", $0) }.joined())
        if declaration.content.encoding == .identity {
            #expect(try Data(contentsOf: await journal.recordingURL(for: id)) == ClinicalDocumentFixture.bytes)
        }
    }

    @Test
    func recordAndEveryAttachmentAreStagedTogetherWithTheirExactBytes() async throws {
        try await Self.collect(Self.files) { journal, sample, _, result in
            let page = try result.get()
            let eventID = try #require(page.eventIDs.first)
            let attempt = try #require(try await journal.prepareAttempt(eventID))
            let documents = try Self.documents(attempt.bytes)
            let attachments = documents.filter { $0.document.meta?.profile?.contains(Profile.healthkitClinicalRecordAttachment) == true }
            let primary = try #require(documents.first { $0.document.meta?.profile?.contains(Profile.healthkitClinicalRecordDocument) == true })
            #expect(documents.count == 4 && attachments.count == 3)
            // The record's resource is an upload, as for a record without files; nothing travels inline.
            #expect(primary.document.content.first?.attachment.data == nil)
            #expect(primary.document.content.first?.attachment.url?.value?.url.absoluteString == Self.resourcePath(sample))
            #expect(Set(attempt.commitment.targetIntent.targets.flatMap(\.outputFullURLs)) == Set(documents.map(\.url)))
            #expect(attempt.recordings.count == 4)
            for stored in attempt.recordings {
                let declaration = try #require(try await journal.recordingTransfer(for: stored.id)).commitment.declaration
                if declaration.outputFullUrl == primary.url {
                    try await Self.expectResource(stored.id, declaration: declaration, record: sample, in: journal)
                    continue
                }
                let attachment = try #require(attachments.first { $0.url == declaration.outputFullUrl })
                let path = try #require(attachment.document.content.first?.attachment.url?.value?.url.absoluteString)
                let file = try #require(Self.files.first { path.hasSuffix("/" + $0.identifier.uuidString.lowercased()) })
                #expect(path == "documents/\(sample.uuid.uuidString.lowercased())/\(file.identifier.uuidString.lowercased())")
                #expect(declaration.attachmentPath == path && declaration.format == RegisteredRecordingFormat.sourceFile.rawValue)
                #expect(declaration.profile == Profile.healthkitClinicalRecordAttachment.value?.url.absoluteString)
                #expect(declaration.content.sourceByteCount == Int64(file.bytes.count))
                #expect(declaration.content.sourceSHA256 == SHA256.hash(data: file.bytes).map { String(format: "%02x", $0) }.joined())
                #expect(attachment.document.content.first?.attachment.contentType?.value?.string == file.contentType.preferredMIMEType)
                #expect(attachment.document.content.first?.attachment.hash?.value?.data() == Data(Insecure.SHA1.hash(data: file.bytes)))
                if declaration.content.encoding == .identity {
                    #expect(try Data(contentsOf: await journal.recordingURL(for: stored.id)) == file.bytes)
                }
            }
            #expect(try await journal.pendingOmissionIDs().isEmpty)
            #expect(try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor != nil)
        }
    }

    @Test
    func fileAboveTheRecordingLimitIsReportedAsAnOmissionOfItsRecord() async throws {
        let large = File(name: "Large.pdf", contentType: .pdf, bytes: Data(repeating: 7, count: 5000), creation: Fixture.date(94))
        let empty = File(name: "Empty", contentType: .data, bytes: Data(), creation: Fixture.date(95))
        try await Self.collect(Self.files + [large, empty]) { journal, sample, _, result in
            let page = try result.get()
            let eventID = try #require(page.eventIDs.first)
            let attempt = try #require(try await journal.prepareAttempt(eventID))
            let documents = try Self.documents(attempt.bytes)
            #expect(documents.count == 4 && attempt.recordings.count == 4)
            let id = try #require(try await journal.pendingOmissionIDs().first)
            let omission = try #require(try await journal.omission(id))
            #expect(omission.kind == .fieldsOmitted && omission.recordValue == sample.uuid.uuidString.lowercased())
            #expect(Set(omission.reasons) == [
                try CollectionOmission.Reason(
                    code: ExchangeGraphRule.mobileInputRecordingPayloadTooLarge.rawValue,
                    location: "HKAttachment[\(large.identifier.uuidString.lowercased())]"
                ),
                try CollectionOmission.Reason(
                    code: ExchangeGraphRule.mobileInputEmptyRecordingSeries.rawValue,
                    location: "HKAttachment[\(empty.identifier.uuidString.lowercased())]"
                )
            ])
            #expect(Set(omission.consentIDs) == Set(attempt.commitment.targetIntent.targets.map(\.consentID)))
        }
    }

    @Test
    func recordAtTheFileLimitsIsStagedWithEveryFileAndEveryOmittedFile() async throws {
        let staged = (0..<Files.maximumStagedFiles).map { File(name: "\($0)", contentType: .data, bytes: Data([UInt8($0)]), creation: Fixture.date(91)) }
        let omitted = (1..<CollectionOmission.maximumReasons).map { File(name: "e\($0)", contentType: .data, bytes: Data(), creation: Fixture.date(92)) }
        try await Self.collect(staged + omitted) { journal, _, _, result in
            let eventID = try #require(try result.get().eventIDs.first)
            let attempt = try #require(try await journal.prepareAttempt(eventID))
            #expect(try Self.documents(attempt.bytes).count == Files.maximumStagedFiles + 1)
            #expect(attempt.recordings.count == Files.maximumStagedFiles + 1)
            let id = try #require(try await journal.pendingOmissionIDs().first)
            let omission = try #require(try await journal.omission(id))
            #expect(omission.reasons.filter { $0.location.hasPrefix("HKAttachment[") }.count == omitted.count)
            #expect(omission.reasons.count <= CollectionOmission.maximumReasons)
        }
    }

    @Test(arguments: ["changed", "too-many", "too-many-omitted"])
    func recordThatCannotCarryEveryFileStopsItsStreamWithoutStagingAnything(mode: String) async throws {
        let files: [File] = switch mode {
        case "too-many":
            (0...Files.maximumStagedFiles).map { File(name: "\($0)", contentType: .data, bytes: Data([UInt8($0)]), creation: Fixture.date(91)) }
        case "too-many-omitted":
            (0..<CollectionOmission.maximumReasons).map { File(name: "\($0)", contentType: .data, bytes: Data(), creation: Fixture.date(91)) }
        default:
            Self.files
        }
        try await Self.collect(files, corruptFirst: mode == "changed") { journal, _, before, result in
            if case .success = result { Issue.record("A record that cannot carry every file was staged") }
            let cursor = try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor
            let deliveries = try await journal.pendingDeliveryIDs(), omissions = try await journal.pendingOmissionIDs()
            #expect(cursor == before && deliveries.isEmpty && omissions.isEmpty)
        }
    }
}

#endif
