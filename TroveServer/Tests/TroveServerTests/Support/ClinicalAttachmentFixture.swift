// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import GroveFHIRContract
import ModelsR4
import SQLKit
import Testing
import TroveAPIClient
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// A clinical note exported by Trove's acquisition with stored files, rekeyed to a test source. The record's document
/// references its uploaded provider resource; each file is an attachment document that references its uploaded recording.
struct ClinicalAttachmentFixture: Sendable {
    struct Attachment: Sendable {
        let recording: RecordingAttachmentFixture
        let bytes: Data
        let contentType: String
    }

    /// How an upload departs from the record, so admission must refuse it.
    enum Alteration: Sendable {
        /// The files' bytes change under their own digests, so only the record's attachment hashes can refuse them.
        case files
        /// The resource's bytes change under their own digests, so only the record's document hash can refuse them.
        case resource
        /// The resource is declared as a file under the attachment profile.
        case resourceDeclaredAsFile
    }

    /// The uploads of a record's resource and files, declared over the record's download clock, changed as `alter` says.
    private struct Upload {
        let record: Data
        let resources: [String: ResourceProxy]
        let directory: URL
        let consent: UUID
        let compressed: Bool
        let alter: Alteration?

        func attachment(_ document: DocumentReference, address: String) throws -> Attachment {
            let content = try #require(document.content.first?.attachment)
            let path = try #require(content.url?.value?.url.absoluteString)
            let bytes = try Data(contentsOf: directory.appendingPathComponent(path))
            let period = try #require(try FHIRRecordingSourcePeriod.period(document, fullURL: address, resources: resources))
            let isFile = document.meta?.profile?.contains(Profile.healthkitClinicalRecordAttachment) == true
            let file = isFile || alter == .resourceDeclaredAsFile
            let profile = file ? FHIRRecordingProjection.clinicalAttachmentProfile : Profile.healthkitClinicalRecordDocument.value?.url.absoluteString
            var source = bytes
            if alter == (isFile ? .files : .resource) { source[source.startIndex] ^= 0xFF }
            let stored = try compressed ? RecordingAttachmentFixture.compress(source) : source
            let declaration = Components.Schemas.RecordingTransferDeclaration(
                attachmentPath: path,
                outputFullUrl: address,
                profile: try #require(profile),
                sourceTypeIdentifier: ClinicalAttachmentFixture.clinicalType,
                format: (file ? RegisteredRecordingFormat.sourceFile : .providerIssuedFHIRJSON).rawValue,
                effectiveAt: try #require(period.start?.value).asNSDate(),
                effectiveEnd: try #require(period.end?.value).asNSDate(),
                content: .init(
                    encoding: compressed ? .zstd : .identity,
                    storedByteCount: Int64(stored.count),
                    storedSHA256: ArtifactStore.digest(stored),
                    sourceByteCount: Int64(source.count),
                    sourceSHA256: ArtifactStore.digest(source)
                ),
                targets: [.init(consentId: consent.uuidString, outputFullUrls: [address])]
            )
            return Attachment(
                recording: .init(record: record, stored: stored, declaration: declaration),
                bytes: bytes,
                contentType: try #require(content.contentType?.value?.string)
            )
        }
    }

    static let clinicalType = "HKClinicalTypeIdentifierClinicalNoteRecord"

    let source: ClinicalEventStoreTests.Fixture
    let record: Data
    let primary: String
    /// The upload of the record's provider resource.
    let resource: Attachment
    let attachments: [Attachment]
    let targets: [Components.Schemas.EventTarget]

    static func requirement() -> CollectionRequirement {
        .init(
            profile: CollectionObservationProfile.clinicalDocument.rawValue,
            sourceKind: .participantApp,
            measurementWindow: .init(calendar: .gregorian, timeZone: "UTC", start: .oldestSample(.init(_type: .oldestSample))),
            sourceTypeIdentifier: clinicalType,
            timeBasis: .clinicalRecordDownload
        )
    }

    static func source(on app: Application) async throws -> ClinicalEventStoreTests.Fixture {
        try await ClinicalEventStoreTests.prepare(on: app, requirements: [[requirement()], [requirement()]])
    }

    static func make(
        source: ClinicalEventStoreTests.Fixture, name: String = "clinical-record-attachments", compressed: Bool = false, alter: Alteration? = nil
    ) throws -> Self {
        let directory = try #require(Bundle.module.url(forResource: "HealthKitClinicalDocuments", withExtension: nil))
            .appendingPathComponent(name)
        let url = directory.appendingPathComponent("bundle.json")
        let original = try ExchangeGraph(validating: Data(contentsOf: url), kind: .active)
        let subjects = (original.bundle.entry ?? []).compactMap { entry -> Identifier? in
            if case .documentReference(let document)? = entry.resource { document.subject?.identifier } else { nil }
        }
        let subject = try #require(subjects.first)
        let participant = try ValidatedExchangeEvent.Identifier(
            system: #require(subject.system?.value?.url.absoluteString), value: #require(subject.value?.value?.string)
        )
        // The record's HealthKit identifier keeps its value under the test source's native-record system.
        let nativeSystems = (original.bundle.entry ?? []).compactMap { entry -> String? in
            if case .documentReference(let document)? = entry.resource {
                document.identifier?.first { $0.type == nil }?.system?.value?.url.absoluteString
            } else {
                nil
            }
        }
        let nativeSystem = try #require(nativeSystems.first)
        let record = try LocalPointEventFixture.bytes(
            source: source.source, fixtureURL: url, participant: participant, nativeSystem: nativeSystem
        )
        let graph = try ExchangeGraph(validating: record, kind: .active)
        let (_, resources) = try FHIRPointProjection.index(#require(graph.bundle.entry))
        let documents = resources.compactMap { address, resource -> (String, DocumentReference)? in
            if case .documentReference(let document) = resource { (address, document) } else { nil }
        }
        let primary = try #require(documents.first { $0.1.meta?.profile?.contains(Profile.healthkitClinicalRecordDocument) == true })
        let consent = source.consentIDs[0]
        let upload = Upload(record: record, resources: resources, directory: directory, consent: consent, compressed: compressed, alter: alter)
        let attachments = try documents
            .filter { $0.1.meta?.profile?.contains(Profile.healthkitClinicalRecordAttachment) == true }
            .map { try upload.attachment($0.1, address: $0.0) }
        return .init(
            source: source,
            record: record,
            primary: primary.0,
            resource: try upload.attachment(primary.1, address: primary.0),
            attachments: attachments.sorted { $0.recording.declaration.attachmentPath < $1.recording.declaration.attachmentPath },
            targets: [.init(consentId: consent.uuidString, outputFullUrls: try ExchangeRecord(validating: record).outputFullURLs)]
        )
    }

    /// The record in the shape before its resource was an upload: the record's document carries the resource inline.
    func inliningResource() throws -> Self {
        var bundle = try #require(JSONSerialization.jsonObject(with: record) as? [String: Any])
        var entries = try #require(bundle["entry"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { $0["fullUrl"] as? String == primary })
        var document = try #require(entries[index]["resource"] as? [String: Any])
        var content = try #require(document["content"] as? [[String: Any]])
        var attachment = try #require(content.first?["attachment"] as? [String: Any])
        attachment["url"] = nil
        attachment["data"] = resource.bytes.base64EncodedString()
        content[0]["attachment"] = attachment
        document["content"] = content
        entries[index]["resource"] = document
        bundle["entry"] = entries
        let bytes = try JSONSerialization.data(withJSONObject: bundle, options: [.sortedKeys, .withoutEscapingSlashes])
        return .init(
            source: source,
            record: try ExchangeRecord(validating: bytes).json,
            primary: primary,
            resource: resource,
            attachments: attachments,
            targets: targets
        )
    }

    /// Uploads every attachment and the record's resource, and submits the record with the bindings `bind` selects, the
    /// resource's last.
    func submit(
        on app: Application,
        token: String?,
        bind: ([Components.Schemas.RecordingAttachmentBinding]) -> [Components.Schemas.RecordingAttachmentBinding] = { $0 }
    ) async throws -> Components.Schemas.EventBatchResult {
        var bindings: [Components.Schemas.RecordingAttachmentBinding] = []
        for attachment in attachments + [resource] {
            let receipt = try await ClinicalRecordingAttachmentTests.upload(attachment.recording, source: source, on: app, token: token)
            bindings.append(.init(
                attachmentPath: attachment.recording.declaration.attachmentPath, transferId: receipt.transferId, artifactId: receipt.artifactId
            ))
        }
        let event = Components.Schemas.EventSubmission(eventBase64: record.base64EncodedString(), targets: targets)
        var request = try ClinicalRecordBundleTests.bundle([event], sourceID: source.source.id)
        request.records[0].recordings = bind(bindings)
        return try #require(try await ClinicalRecordingAttachmentTests.submit(request, source: source, on: app, token: token).first)
    }

    /// The study's grant of each output, by its address in the record.
    func grants(study: UUID, on app: Application) async throws -> [String: UUID] {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT g.id, n.full_url FROM study_data_grants g JOIN clinical_event_nodes n ON n.id = g.node_id
            WHERE g.study_id = \(bind: study)
            """)
            .all()
        return try Dictionary(uniqueKeysWithValues: rows.map {
            try ($0.decode(column: "full_url", as: String.self), $0.decode(column: "id", as: UUID.self))
        })
    }

    func withdraw(on app: Application) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: source.enrollmentIDs[0])
        }
    }

    func retract(on app: Application) async throws {
        let bytes = try RetractionEventFixture.bytes(activeBytes: record)
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-only")
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            _ = try await ClinicalEventStore(database: app.db).accept(
                event, sourceID: source.source.id, targets: [], installation: source.installation
            )
        }
    }
}
