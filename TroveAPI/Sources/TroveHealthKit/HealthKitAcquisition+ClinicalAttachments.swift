//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if canImport(HealthKit)

import Crypto
import Foundation
import GroveFHIRContract
import GroveHealthKit
import GroveHealthKitFHIR
import HealthKit
import ModelsR4
import TroveAPIClient
import TroveAPITypes


extension HealthKitAcquisition {
    /// A document sample's staged bytes: one file recording, or a clinical record with the files HealthKit stores with it.
    enum DocumentRead: Sendable {
        case file(HealthKitRecordingFile)
        #if !os(watchOS)
        case clinicalRecord(ClinicalRecordFiles)
        #endif
    }
}


#if !os(watchOS)
extension HealthKitAcquisition {
    /// A clinical record and every file HealthKit stores with it. The record's provider resource is staged as its own
    /// recording, as for a record without files; each file within the recording byte limit is staged with its exact bytes
    /// as its own recording; a file Trove cannot carry is named, with its reason, in the record's omission.
    struct ClinicalRecordFiles: Sendable {
        /// One file as `HKObject.copyAttachments(from:into:)` copied it, with its size and digests.
        struct Copy: Sendable {
            let identifier: UUID
            let url: URL
            let byteCount: Int
            let sha1: Data
            let sha256: Data
            /// The exporter's description of the file, carried as the given payload.
            let attachment: @Sendable (HealthKitFHIRExporter.Record.ClinicalAttachment.Payload) -> HealthKitFHIRExporter.Record.ClinicalAttachment
        }

        struct Staged: Sendable {
            let attachment: HealthKitFHIRExporter.Record.ClinicalAttachment
            let file: RecordingFile
            let relativePath: String
        }

        /// A record bundle binds the record's resource and at most this many uploaded files, so a record with more files
        /// stops its stream.
        static let maximumStagedFiles = 128

        let record: HKClinicalRecord
        /// The record's provider resource, staged for export with its files.
        let resource: HealthKitRecordingFile
        let staged: [Staged]
        let omissions: [CollectionOmission.Reason]

        var exportRecord: HealthKitFHIRExporter.Record {
            .clinicalRecord(resource, attachments: staged.map(\.attachment))
        }

        /// Stages each copy within `maximumByteCount` under `documents/<record>/<attachment>` beside `resource`, the
        /// record's staged provider resource. An empty file or one above the limit is not staged and becomes an omission
        /// reason; any other failure throws, so no record leaves without a file it could carry.
        init(record: HKClinicalRecord, resource: HealthKitRecordingFile, copies: [Copy], maximumByteCount: Int) throws {
            // A record that cannot carry every file is refused before any file is staged. An omission states at most
            // `CollectionOmission.maximumReasons`; one is kept for the exporter's own warning.
            let stageable = copies.filter { (1...maximumByteCount).contains($0.byteCount) }.count
            guard stageable <= Self.maximumStagedFiles, copies.count - stageable < CollectionOmission.maximumReasons else {
                throw EventDeliveryJournal.JournalError.recordTooLarge
            }
            var staged: [Staged] = []
            var omissions: [CollectionOmission.Reason] = []
            for copy in copies {
                let identifier = copy.identifier.uuidString.lowercased()
                guard copy.byteCount > 0, copy.byteCount <= maximumByteCount else {
                    let rule: ExchangeGraphRule = copy.byteCount == 0 ? .mobileInputEmptyRecordingSeries : .mobileInputRecordingPayloadTooLarge
                    omissions.append(try CollectionOmission.Reason(code: rule.rawValue, location: "HKAttachment[\(identifier)]"))
                    continue
                }
                let file = try RecordingFile.stage(copying: copy.url, maximumByteCount: maximumByteCount)
                guard file.byteCount == copy.byteCount, try Self.sha256(file) == copy.sha256 else {
                    throw RecordingFile.FileError.sourceChanged
                }
                let path = "documents/\(record.uuid.uuidString.lowercased())/\(identifier)"
                staged.append(Staged(
                    attachment: copy.attachment(.sidecar(path: path, byteCount: copy.byteCount, sha1: copy.sha1)),
                    file: file,
                    relativePath: path
                ))
            }
            self.record = record
            self.resource = resource
            self.staged = staged
            self.omissions = omissions
        }

        /// Copies every file HealthKit stores with `record` and stages them with the record's resource, or returns `nil`
        /// for a record without files. The copies live in a private temporary directory only until they are staged.
        static func read(_ record: HKClinicalRecord, from healthStore: HKHealthStore, maximumByteCount: Int) async throws -> Self? {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("trove-clinical-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let copies = try await record.copyAttachments(from: healthStore, into: directory)
            guard !copies.isEmpty else {
                return nil
            }
            let resource = try await HealthKitRecordingFile.clinicalRecordResource(
                record, relativePath: "documents/\(record.uuid.uuidString.lowercased()).json", maximumByteCount: maximumByteCount
            )
            return try Self(
                record: record,
                resource: resource,
                copies: copies.map { copy in
                    Copy(identifier: copy.attachment.identifier, url: copy.url, byteCount: copy.byteCount, sha1: copy.sha1, sha256: copy.sha256) {
                        HealthKitFHIRExporter.Record.ClinicalAttachment(copy.attachment, payload: $0)
                    }
                },
                maximumByteCount: maximumByteCount
            )
        }

        private static func sha256(_ file: RecordingFile) throws -> Data {
            var hasher = SHA256()
            try file.readChunks { hasher.update(data: $0) }
            return Data(hasher.finalize())
        }
    }

    /// One staged file and the document output that references it.
    private struct Upload {
        let file: RecordingFile
        let path: String
        let url: String
        let profile: String
        let format: RegisteredRecordingFormat

        func transfer(sourceType: String, start: Date, end: Date, consents: [UUID]) throws -> PreparedRecordingTransfer {
            try PreparedRecordingTransfer(
                file: file,
                attachmentPath: path,
                outputFullURL: url,
                profile: profile,
                sourceTypeIdentifier: sourceType,
                format: format,
                effectiveAt: start,
                effectiveEnd: end,
                consentIDs: consents
            )
        }
    }

    /// The payload of a clinical record exported with its files: one uploaded recording for the record's document, as for
    /// a record without files, and one per attachment document, all selected by the record's download time and targeted
    /// together.
    static func clinicalRecordPayload(
        for record: ExchangeRecord,
        files: ClinicalRecordFiles,
        stream: HealthKitQueryDefinition.Stream,
        snapshot: ParticipantCollectionSnapshot,
        nativeConsents: Set<UUID>
    ) throws -> (payload: EventDeliveryJournal.Payload, declarations: [Components.Schemas.RecordingTransferDeclaration])? {
        guard record.json.count <= EventSubmissionLimits.maximumEventBytes else { throw EventDeliveryJournal.JournalError.recordTooLarge }
        guard let attachmentProfile = Profile.healthkitClinicalRecordAttachment.value?.url.absoluteString else {
            throw AcquisitionError.unsupportedDelta
        }
        let graph = try ExchangeGraph(validating: record.json, kind: .active)
        let documents = recordingDocuments(graph)
        let primary = documents.filter { claims($0.1, stream.recordingProfile) }
        let attachments = documents.filter { claims($0.1, attachmentProfile) }
        let staged = Dictionary(files.staged.map { ($0.relativePath, $0) }) { first, _ in first }
        guard primary.count == 1, let (primaryURL, document) = primary.first, primary.count + attachments.count == documents.count,
              document.content.first?.attachment.url?.value?.url.absoluteString == files.resource.relativePath,
              record.outputFullURLs.count == documents.count, Set(record.outputFullURLs) == Set(documents.map(\.0)),
              attachments.count == staged.count, staged.count == files.staged.count else {
            throw AcquisitionError.unsupportedDelta
        }
        let (start, end) = try recordingSelectionTime(graph: graph, document: document, stream: stream)
        let consents = try snapshot.consentIDs(
            profile: stream.profile, start: start, end: end, sourceTypeIdentifier: stream.sourceTypeIdentifier, timeBasis: stream.timeBasis
        )
        .filter { nativeConsents.contains($0) }
        guard !consents.isEmpty else {
            return nil
        }
        let sourceType = try sampleType(for: stream).identifier
        var paths: Set<String> = [files.resource.relativePath]
        let resource = Upload(
            file: files.resource.file,
            path: files.resource.relativePath,
            url: primaryURL,
            profile: stream.recordingProfile,
            format: files.resource.format
        )
        let uploads = try [resource] + attachments.map { url, attachment in
            guard let path = attachment.content.first?.attachment.url?.value?.url.absoluteString, let file = staged[path],
                  paths.insert(path).inserted else {
                throw AcquisitionError.unsupportedDelta
            }
            return Upload(file: file.file, path: path, url: url, profile: attachmentProfile, format: .sourceFile)
        }
        let transfers = try uploads.map { try $0.transfer(sourceType: sourceType, start: start, end: end, consents: consents) }
        let payload = EventDeliveryJournal.Payload(
            bytes: record.json,
            targets: consents.map { .init(consentID: $0, outputFullURLs: record.outputFullURLs) },
            recordings: transfers.map(\.recording),
            selectedAt: start
        )
        return (payload, transfers.map(\.declaration))
    }

    private static func claims(_ document: DocumentReference, _ profile: String) -> Bool {
        document.meta?.profile?.contains { $0.value?.url.absoluteString == profile } == true
    }
}
#endif

#endif
