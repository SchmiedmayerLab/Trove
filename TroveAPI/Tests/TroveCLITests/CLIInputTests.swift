//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import Synchronization
import Testing
import TroveAPIClient
import TroveAPITypes


#if canImport(FoundationNetworking)
import FoundationNetworking


#endif
@testable import TroveCLI


struct CLIInputTests {
    @Test(arguments: [
        "http://research.example/api/v0", "https://user:password@research.example", "https://research.example?token=hidden",
        "https://research.example#fragment", "file:///tmp/api", "http://127.0.0.2/api/v0", "http://localhost/api/v0"
    ])
    func refusesUnsafeEndpoints(value: String) {
        #expect(throws: CLIError.invalidEndpoint) {
            try ConnectionOptions.endpoint(value, allowInsecureLoopback: true)
        }
    }

    @Test
    func requiresExplicitLoopbackOptIn() throws {
        #expect(throws: CLIError.invalidEndpoint) {
            try ConnectionOptions.endpoint("http://127.0.0.1:8080/api/v0", allowInsecureLoopback: false)
        }
        #expect(try ConnectionOptions.endpoint("http://127.0.0.1:8080/api/v0", allowInsecureLoopback: true).host == "127.0.0.1")
        #expect(try ConnectionOptions.endpoint("https://research.example/api/v0", allowInsecureLoopback: false).scheme == "https")
    }

    @Test(arguments: ["", "\n", "credential\r\nInjected: value", "credential with spaces", "é"])
    func rejectsMalformedCredentials(value: String) {
        #expect(throws: CLIError.invalidCredential) {
            try CredentialInput.token(from: Data(value.utf8))
        }
    }

    @Test
    func boundsCredentialSizeAndTrimsTrailingNewline() throws {
        #expect(throws: CLIError.invalidCredential) {
            try CredentialInput.token(from: Data(repeating: 65, count: 16_385))
        }
        #expect(try CredentialInput.token(from: Data("synthetic-test-credential\n".utf8)) == "synthetic-test-credential")
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: nil, standardInput: false) }
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: "/unused", standardInput: true) }
    }

    @Test
    func acceptsOnlyOwnerOnlyRegularCredentialFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-cli-credentials-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("credential")
        try Data("synthetic-test-credential".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try CredentialInput.read(file: file.path, standardInput: false) == "synthetic-test-credential")
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: file.path, standardInput: false) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: link.path, standardInput: false) }
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: directory.path, standardInput: false) }
    }

    #if os(macOS)
    @Test
    func rejectsTokenFileWithAnExtendedReadGrant() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-cli-acl-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("token")
        try Data("synthetic-test-credential".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow read", file.path]
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
        #expect(throws: CLIError.invalidCredential) { try CredentialInput.read(file: file.path, standardInput: false) }
    }
    #endif

    @Test
    func refusesEveryRedirect() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = try #require(URL(string: "https://research.example/api/v0"))
        let destination = try #require(URL(string: "https://other.example/capture"))
        let response = try #require(HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil, headerFields: nil))
        let refused = Mutex(false)
        RefuseRedirects().urlSession(
            session, task: session.dataTask(with: original), willPerformHTTPRedirection: response, newRequest: URLRequest(url: destination)
        ) { request in
            refused.withLock { $0 = request == nil }
        }
        #expect(refused.withLock { $0 })
    }

    @Test
    func publicationRequiresExplicitReceiptAndCannotAcceptDelegation() throws {
        let common = ["study", "publish", UUID().uuidString, "--server", "https://research.example", "--token-stdin"]
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(common) }
        let complete = common + ["--revision", UUID().uuidString, "--validation", UUID().uuidString]
        #expect(try TroveCommand.parseAsRoot(complete) is PublishStudy)
        #expect(throws: (any Error).self) {
            try TroveCommand.parseAsRoot(complete + ["--delegation", UUID().uuidString])
        }
    }

    /// A request file with a member its schema does not declare is refused before any request, also inside hand-written
    /// content types; the same file without it decodes, and a response with that member still decodes.
    @Test
    func requestFilesRejectUnknownMembersWhileResponsesTolerateThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-cli-input-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        func file(_ text: String) throws -> String {
            let url = directory.appendingPathComponent("\(UUID()).json")
            try Data(text.utf8).write(to: url)
            return url.path
        }
        let create = #"{"title":"Example Study","sourceLanguage":"en","icon":"heart"}"#
        let edit = #"""
        {"details":{"sourceLanguage":"en","content":{"en":{"title":"Example Study"}}},"consent":{"en-US":{"title":"Consent","content":"Text"}}}
        """#
        #expect(try CLIInput.decode(Components.Schemas.StudyCreateInput.self, file: file(create)).title == "Example Study")
        #expect(try CLIInput.decode(Components.Schemas.StudyPatchInput.self, file: file(edit)).details?.source.title == "Example Study")
        let refused: [(any Decodable.Type, String)] = [
            (Components.Schemas.StudyCreateInput.self, create.replacingOccurrences(of: #""icon""#, with: #""extra":1,"icon""#)),
            (
                Components.Schemas.StudyPatchInput.self,
                edit.replacingOccurrences(
                    of: #"{"title":"Example Study"}"#,
                    with: #"{"title":"Example Study","extra":1}"#
                )
            ),
            (Components.Schemas.StudyPatchInput.self, edit.replacingOccurrences(of: #""content":"Text"}"#, with: #""content":"Text","extra":1}"#))
        ]
        for (type, text) in refused {
            #expect(text.contains("extra"))
            #expect(throws: CLIError.invalidInput) { try CLIInput.decode(type, file: file(text)) }
        }
        let response = Data(#"{"title":"Consent","content":"Text","extra":1}"#.utf8)
        #expect(try JSONDecoder().decode(ConsentContent.self, from: response).title == "Consent")
        let details = Data(#"{"sourceLanguage":"en","content":{"en":{"title":"Example Study","extra":1}},"extra":1}"#.utf8)
        #expect(try JSONDecoder().decode(StudyDetailData.self, from: details).source.title == "Example Study")
        let healthData = Data(#"{"sampleTypes":[],"historicalDataCollection":{"enabled":false,"extra":1},"extra":1}"#.utf8)
        #expect(try JSONDecoder().decode(Components.Schemas.HealthDataComponentData.self, from: healthData).sampleTypes.isEmpty)
        let instrument = Data(#"{"name":"Survey","data":{"questionnaire":"{}","extra":1},"extra":1}"#.utf8)
        #expect(try JSONDecoder().decode(Components.Schemas.QuestionnaireComponentInput.self, from: instrument).name == "Survey")
    }

    @Test
    func draftEditRequiresRevisionAndTypedJSONFile() throws {
        let common = ["study", "edit", UUID().uuidString, "--server", "https://research.example", "--token-stdin", "--file", "edit.json"]
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(common) }
        let command = try #require(TroveCommand.parseAsRoot(common + ["--revision", UUID().uuidString]) as? EditStudy)
        #expect(command.file == "edit.json")
    }
}
