// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import Vapor


extension SyntheticStudyScenarioTests {
    static var authorsFromDocuments: Bool { Environment.get("TROVE_TEST_JOINED_DOCUMENT_AUTHORING") == "1" }

    static func documentWorkerSocket() throws -> String? {
        guard authorsFromDocuments else {
            return nil
        }
        let socket = try #require(Environment.get("TROVE_TEST_AUTHORING_WORKER_SOCKET"))
        try #require(socket.hasPrefix("/"))
        return socket
    }

    static func documentAuthoring(
        cli: SyntheticStudyExportCLI?, researcher: String?
    ) throws -> ((UUID, UUID) async throws -> Void)? {
        guard authorsFromDocuments else {
            return nil
        }
        let executable = try #require(cli)
        let bearer = try #require(researcher)
        let fingerprint = try #require(Environment.get("AUTHORING_EXTRACTOR_SHA256"))
        try #require(fingerprint.wholeMatch(of: #/[a-f0-9]{64}/#) != nil)
        let repository = AuthoringJobTests.fixtures
            .appending(path: "../../../..", directoryHint: .isDirectory)
            .standardized
        return { study, component in
            try await executable.verifyDocumentAuthoring(
                in: repository, fingerprint: fingerprint, bearer: bearer, target: (study, component)
            )
            print("Verified restricted document extraction and reviewed apply for study \(study.uuidString)")
        }
    }
}
