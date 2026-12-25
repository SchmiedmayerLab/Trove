//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPITypes
import ZIPFoundation


enum StudyPublicationArchive {
    private static var expandedLimitExceeded: ServerError {
        .init(
            status: .contentTooLarge,
            title: "Study Archive Limit Exceeded",
            detail: "A study archive supports \(PublicationArchiveBudget.maximumEntries) entries and "
                + "\(PublicationArchiveBudget.maximumExpandedBytes / (1024 * 1024)) MiB of expanded data"
        )
    }

    static func write(directory: URL) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let directory = directory.resolvingSymlinksInPath()
        let baseName = directory.lastPathComponent
        let basePath = directory.path
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else {
            throw ServerError.internalServerError("Failed to enumerate bundle directory")
        }

        var budget = PublicationArchiveBudget()
        for case let url as URL in enumerator {
            let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey])
            let relativePath = url.resolvingSymlinksInPath().path.replacingOccurrences(of: basePath + "/", with: "")
            let entryPath = "\(baseName)/\(relativePath)"
            if resourceValues.isDirectory == true {
                guard budget.includeEntry(expandedBytes: 0) else { throw expandedLimitExceeded }
                try archive.addEntry(
                    with: entryPath + "/",
                    type: .directory,
                    uncompressedSize: Int64(0),
                    provider: { (_: Int64, _: Int) in Data() }
                )
            } else {
                try addFile(at: url, path: entryPath, to: archive, budget: &budget)
            }
        }

        guard let data = archive.data else {
            throw ServerError.internalServerError("Failed to create ZIP archive")
        }
        guard data.count <= PublicationArchiveBudget.maximumZIPBytes else {
            throw ServerError.badRequest("Artifact exceeds the supported size limit")
        }
        return data
    }

    private static func addFile(at url: URL, path: String, to archive: Archive, budget: inout PublicationArchiveBudget) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let byteCount = try file.seekToEnd()
        guard budget.includeEntry(expandedBytes: byteCount) else { throw expandedLimitExceeded }

        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(byteCount), compressionMethod: .deflate) { position, size in
            if size == 0 {
                return Data()
            }
            try file.seek(toOffset: UInt64(position))
            guard let bytes = try file.read(upToCount: size), bytes.count == size else {
                throw ServerError.internalServerError("Study bundle file ended during archive writing")
            }
            return bytes
        }
    }
}
