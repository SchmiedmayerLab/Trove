// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
@_spi(APISupport) import GroveStudyDefinition
import TroveAPIServer


/// Writes the immutable study archive.
extension StudyBundleService {
    func writeBundleZip(
        studyId: UUID,
        definition: StudyDefinition,
        files: [StudyBundle.FileResourceInput],
        collectionPolicy: PublishedCollectionPolicy,
        taskDefinitions: Data?
    ) throws -> Data {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = tempDir.appendingPathComponent("\(studyId).\(StudyBundle.fileExtension)", isDirectory: true)

        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let policyURL = tempDir.appendingPathComponent(PublishedCollectionPolicy.filename)
        try collectionPolicy.archiveBytes().write(to: policyURL, options: .atomic)
        let policyFile = StudyBundle.FileResourceInput(pathInBundle: PublishedCollectionPolicy.filename, contentsOf: policyURL)

        let bundle: StudyBundle
        do {
            let archiveFiles = try files + [policyFile] + Self.taskDefinitionsFile(taskDefinitions, in: tempDir)
            bundle = try StudyBundle.writeToDisk(at: bundleURL, definition: definition, files: archiveFiles)
        } catch StudyBundle.CreateBundleError.failedValidation {
            throw ServerError(
                status: .unprocessableContent, title: "Invalid Study Bundle", detail: "Study resources do not satisfy bundle requirements"
            )
        } catch is DecodingError {
            throw ServerError(status: .unprocessableContent, title: "Invalid Study Bundle", detail: "Study resources contain invalid structured data")
        } catch {
            throw ServerError.internalServerError("Failed to build study bundle")
        }
        guard definition.validate(in: bundle) else {
            throw ServerError(
                status: .unprocessableContent,
                title: "Invalid Study Bundle",
                detail: "Study schedules and resources must reference existing components"
            )
        }

        return try StudyPublicationArchive.write(directory: bundleURL)
    }
}
