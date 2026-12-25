//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import Testing
@testable import TroveCLI


struct InferenceCommandTests {
    private let key = ["dC5F94cE", "9773", "476c", "aC8a", "624Bb6A1f1e1"].joined(separator: "-")

    private func rotateArguments() -> [String] {
        ["inference", "rotate", UUID().uuidString, "--group", UUID().uuidString, "--server", "https://research.example/api/v0"]
    }

    @Test
    func requiresAValidExplicitRetryKey() throws {
        let args = rotateArguments() + ["--credential-stdin"]
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(args) }
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(args + ["--idempotency-key", "invalid"]) }
        let command = try #require(TroveCommand.parseAsRoot(args + ["--idempotency-key", key]) as? InferenceCommand.RotateInferenceCredential)
        #expect(command.credential.idempotencyKey == key)
    }

    @Test
    func platformDefaultGrantRequiresBothExactValues() throws {
        let group = UUID()
        let revision = UUID()
        let args = [
            "inference", "create", "--group", group.uuidString, "--route", "registered", "--label", "Study",
            "--server", "https://research.example/api/v0", "--idempotency-key", key, "--credential-stdin"
        ]
        func command(_ flags: [String]) throws -> InferenceCommand.CreateInferenceConnection {
            try #require(TroveCommand.parseAsRoot(args + flags) as? InferenceCommand.CreateInferenceConnection)
        }
        #expect(try command([]).selectedDefaultGrant() == nil)
        let revisionFlags = ["--default-revision", revision.uuidString]
        #expect(throws: CLIError.invalidInput) { try command(revisionFlags).selectedDefaultGrant() }
        #expect(throws: CLIError.invalidInput) { try command(["--grant-sequence", "17"]).selectedDefaultGrant() }
        for invalid in ["0", "01", "-1", "9223372036854775808"] {
            #expect(throws: CLIError.invalidInput) { try command(revisionFlags + ["--grant-sequence=\(invalid)"]).selectedDefaultGrant() }
        }
        let grant = try #require(try command(revisionFlags + ["--grant-sequence", "17"]).selectedDefaultGrant())
        #expect(grant.groupId == group.uuidString)
        #expect(grant.defaultRevision == revision.uuidString)
        #expect(grant.grantSequence == "17")
    }

    @Test
    func refusesToReadBothSecretsFromStdin() async throws {
        let args = rotateArguments() + ["--idempotency-key", key, "--credential-stdin", "--token-stdin"]
        var command = try #require(TroveCommand.parseAsRoot(args) as? InferenceCommand.RotateInferenceCredential)
        await #expect(throws: CLIError.invalidCredential) { try await command.run() }
    }

    @Test
    func requiresExactlyOneProviderCredentialSource() throws {
        let args = rotateArguments() + ["--idempotency-key", key]
        let missing = try #require(TroveCommand.parseAsRoot(args) as? InferenceCommand.RotateInferenceCredential)
        let multiple = try #require(
            TroveCommand.parseAsRoot(args + ["--credential-file", "/unused", "--credential-stdin"]) as? InferenceCommand.RotateInferenceCredential
        )
        #expect(throws: CLIError.invalidCredential) { try missing.credential.read(bearerFromStdin: false) }
        #expect(throws: CLIError.invalidCredential) { try multiple.credential.read(bearerFromStdin: false) }
    }

    @Test
    func stdinAcceptsAPipeAndRejectsAFile() throws {
        let args = rotateArguments() + ["--idempotency-key", key, "--credential-stdin"]
        let command = try #require(TroveCommand.parseAsRoot(args) as? InferenceCommand.RotateInferenceCredential)
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("synthetic-provider".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(try command.credential.read(bearerFromStdin: false, stdin: pipe.fileHandleForReading) == "synthetic-provider")

        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: #filePath))
        defer { try? file.close() }
        #expect(throws: CLIError.invalidCredential) { try command.credential.read(bearerFromStdin: false, stdin: file) }
    }

    @Test
    func acceptsExactProviderBytesOnlyFromOwnerOnlyRegularFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-inference-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("credential")
        let link = directory.appendingPathComponent("link")
        let secret = "synthetic!provider:credential"
        try Data(secret.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let args = rotateArguments() + ["--idempotency-key", key, "--token-stdin", "--credential-file"]
        let command = try #require(TroveCommand.parseAsRoot(args + [file.path]) as? InferenceCommand.RotateInferenceCredential)
        #expect(try command.credential.read(bearerFromStdin: true) == secret)

        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let symlink = try #require(TroveCommand.parseAsRoot(args + [link.path]) as? InferenceCommand.RotateInferenceCredential)
        #expect(throws: CLIError.invalidCredential) { try symlink.credential.read(bearerFromStdin: true) }
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        #expect(throws: CLIError.invalidCredential) { try command.credential.read(bearerFromStdin: true) }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for invalid in ["", "synthetic\n", "with spaces", "é", String(repeating: "a", count: 4097)] {
            try Data(invalid.utf8).write(to: file)
            #expect(throws: CLIError.invalidCredential) { try command.credential.read(bearerFromStdin: true) }
        }
    }

    #if os(macOS)
    @Test
    func rejectsCredentialFileWithAnExtendedReadGrant() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trove-inference-acl-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("credential")
        try Data("synthetic-provider".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow read", file.path]
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
        let args = rotateArguments() + ["--idempotency-key", key, "--credential-file", file.path]
        let command = try #require(TroveCommand.parseAsRoot(args) as? InferenceCommand.RotateInferenceCredential)
        #expect(throws: CLIError.invalidCredential) { try command.credential.read(bearerFromStdin: false) }
    }
    #endif
}
