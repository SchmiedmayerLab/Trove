// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer


struct StudyExportReadyRecordTests {
    @Test
    func recoveryDescriptorUsesSameImmutableReadyJobChecks() async throws {
        let provider = ArchiveTestStorage()
        let storage = ObjectStorageService(provider: provider)
        let snapshot = ExportMembership.Header(
            studyID: UUID(),
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: ExportScope.full,
            subjectOwners: nil
        )
        let sink = try StudyExportArchiveSink(storage: storage, jobID: snapshot.id, segmentSize: 2)
        try await sink.write(Data("abcde".utf8))
        let original = try await sink.finish()
        var manifest = snapshot.manifest(outputCount: 0)
        manifest.status = .ready
        manifest.preparation = nil
        manifest.recordCount = 0
        manifest.byteCount = Int(original.byteCount)
        manifest.sha256 = original.contentSHA256
        let encoder = JSONEncoder()
        let ready = try StudyExportReadyRecord(snapshot: snapshot, manifestData: encoder.encode(manifest), recordCount: 0)
        let persisted = try encoder.encode(original)
        let descriptor = try ready.archiveDescriptor(persisted: persisted, attemptID: original.scope.attemptID)
        #expect(descriptor == original)
        let expected = await provider.evidence
        #expect(try await descriptor.recoveryEvidence(from: storage, maximumObjects: 10, maximumStoredBytes: 1024) == expected)
        #expect(throws: (any Error).self) { _ = try ready.archiveDescriptor(persisted: persisted, attemptID: UUID()) }
        let wrongJob = StudyExportArchiveStorage.Descriptor(
            scope: .init(jobID: UUID(), attemptID: original.scope.attemptID),
            byteCount: original.byteCount,
            segmentSize: original.segmentSize,
            rootsSHA256: original.rootsSHA256,
            contentSHA256: original.contentSHA256
        )
        #expect(throws: (any Error).self) {
            _ = try ready.archiveDescriptor(persisted: encoder.encode(wrongJob), attemptID: original.scope.attemptID)
        }
        var wrongLength = manifest
        wrongLength.byteCount = Int(original.byteCount) + 1
        manifest.sha256 = String(repeating: "0", count: 64)
        for invalid in [wrongLength, manifest] {
            let wrongContent = try StudyExportReadyRecord(snapshot: snapshot, manifestData: encoder.encode(invalid), recordCount: 0)
            #expect(throws: StudyExportArchiveStorage.Failure.integrityMismatch) {
                _ = try wrongContent.archiveDescriptor(persisted: persisted, attemptID: original.scope.attemptID)
            }
        }
    }

    @Test
    func recoveredManifestMustMatchStudyJobScopeAndReadyState() throws {
        let snapshot = ExportMembership.Header(
            studyID: UUID(),
            id: UUID(),
            projectionSeed: UUID(),
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            versions: .current,
            scope: ExportScope.full,
            subjectOwners: nil
        )
        var manifest = snapshot.manifest(outputCount: 0)
        manifest.status = .ready
        manifest.preparation = nil
        manifest.recordCount = 0
        manifest.byteCount = 5
        manifest.sha256 = String(repeating: "a", count: 64)
        let encoder = JSONEncoder()
        var wrongStudy = manifest
        wrongStudy.studyId = UUID().uuidString
        var wrongJob = manifest
        wrongJob.id = UUID().uuidString
        var wrongScope = manifest
        wrongScope.scope?.clinicalDocuments = false
        var missingScope = manifest
        missingScope.scope = nil
        var queued = manifest
        queued.status = .queued
        for invalid in [wrongStudy, wrongJob, wrongScope, missingScope, queued] {
            #expect(throws: (any Error).self) {
                _ = try StudyExportReadyRecord(snapshot: snapshot, manifestData: encoder.encode(invalid), recordCount: 0)
            }
        }
        #expect(throws: (any Error).self) {
            _ = try StudyExportReadyRecord(snapshot: snapshot, manifestData: encoder.encode(manifest), recordCount: 1)
        }
    }
}
