//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


/// The commit the server image was built from.
///
/// The image build writes it to ``fileName`` in the working directory from the same build argument as the image's
/// `org.opencontainers.image.revision` label, so deployment configuration cannot report a different commit.
struct SourceRevision: Sendable, Equatable {
    static let fileName = "source-revision"

    let value: String

    init(_ value: String) throws {
        guard value.utf8.count == 40, value.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            throw ServerError.internalServerError("The source revision must be a full lowercase commit hash")
        }
        self.value = value
    }

    /// Reads the revision the image build recorded in `directory`. A build without one, such as a local build, has none.
    static func load(directory: String) throws -> SourceRevision? {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try SourceRevision(String(contentsOf: url, encoding: .utf8))
    }
}
