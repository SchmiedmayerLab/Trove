//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer
import VaporTesting


struct SourceRevisionTests {
    static let revision = "0123456789abcdef0123456789abcdef01234567"

    /// The revision is public; it is the only unauthenticated route besides the health check and the browser forms.
    static var publicRoutes: Set<String> {
        ["GET /\(apiBasePath)/revision"]
    }

    @Test
    func reportsTheBuildRevisionWithoutAuthentication() async throws {
        try await TestApp.withApp(token: .none, sourceRevision: try SourceRevision(Self.revision)) { app, _ in
            let response = try await app.sendRequest(.GET, "\(apiBasePath)/revision")
            #expect(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            #expect(response.headers.contentType == .json)
            let body = try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: String]
            #expect(body == ["revision": Self.revision])
        }
    }

    @Test
    func ignoresCredentials() async throws {
        try await TestApp.withApp(sourceRevision: try SourceRevision(Self.revision)) { app, token in
            for authorization in [try #require(token), "not-a-token"] {
                let response = try await app.sendRequest(.GET, "\(apiBasePath)/revision", beforeRequest: { request in
                    request.headers.bearerAuthorization = .init(token: authorization)
                })
                #expect(response.status == .ok)
                let body = try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: String]
                #expect(body == ["revision": Self.revision])
            }
        }
    }

    @Test
    func buildWithoutRevisionIsUnavailable() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let response = try await app.sendRequest(.GET, "\(apiBasePath)/revision")
            #expect(response.status == .serviceUnavailable)
            #expect(response.headers.contentType?.description.hasPrefix("application/problem+json") == true)
            let body = try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any]
            #expect(body?["title"] as? String == "Source Revision Unavailable")
            #expect(body?["status"] as? Int == 503)
        }
    }

    @Test
    func acceptsOnlyFullLowercaseCommitHashes() throws {
        #expect(try SourceRevision(Self.revision).value == Self.revision)
        let invalidValues = [
            "", Self.revision.uppercased(), String(Self.revision.dropLast()), Self.revision + "0", Self.revision + "\n",
            String(Self.revision.dropLast()) + "g"
        ]
        for invalid in invalidValues {
            #expect(throws: ServerError.self) { try SourceRevision(invalid) }
        }
    }

    @Test
    func readsTheRevisionTheImageBuildRecorded() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(SourceRevision.fileName)

        #expect(try SourceRevision.load(directory: directory.path) == nil)
        try Data(Self.revision.utf8).write(to: file)
        #expect(try SourceRevision.load(directory: directory.path) == SourceRevision(Self.revision))
        try Data("unknown".utf8).write(to: file)
        #expect(throws: ServerError.self) { try SourceRevision.load(directory: directory.path) }
    }
}
