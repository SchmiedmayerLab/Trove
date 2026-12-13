// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPITypes
import TroveServer
import Vapor


/// Runs the actual executable against an isolated test application.
struct SyntheticStudyExportCLI {
    struct AcceptedCompletion: Encodable {
        let taskId: String
        let receiptId: String
        let version: Int64
        let subjectSystem: String
        let subjectId: String
        let homeVitals: Bool

        var reference: String { "QuestionnaireResponse/\(receiptId)/_history/\(version)" }

        init(receipt: Components.Schemas.TaskCompletionReceipt, version: Int64, homeVitals: Bool = false) {
            taskId = receipt.taskId
            receiptId = receipt.id.lowercased()
            self.version = version
            subjectSystem = receipt.subjectIdentifier.system
            subjectId = receipt.subjectIdentifier.value
            self.homeVitals = homeVitals
        }
    }

    struct SourceVersions: Encodable {
        let healthkit: [String]
        let withings: [String]
    }

    private let executable: URL
    private let port: Int

    static func withConfigured(on app: Application, _ run: (Self?) async throws -> Void) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["TROVE_TEST_CLI_PATH"] else {
            try #require(environment["TROVE_REQUIRE_FULL_VALIDATOR"] != "1", "Build trove and set TROVE_TEST_CLI_PATH")
            try await run(nil)
            return
        }
        try #require(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path))
        try await app.asyncBoot()
        try await app.http.server.shared.start(address: .hostname("127.0.0.1", port: 0))
        do {
            let port = try #require(app.http.server.shared.localAddress?.port)
            try await run(Self(executable: URL(fileURLWithPath: path), port: port))
        } catch {
            await app.http.server.shared.shutdown()
            throw error
        }
        await app.http.server.shared.shutdown()
    }

    private static func receipt<Value: Decodable>(_ type: Value.Type, at path: URL) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try TroveDateTranscoder().decode($0.singleValueContainer().decode(String.self)) }
        return try decoder.decode(type, from: Data(contentsOf: path))
    }

    private static func withOutputDirectory<Value>(_ operation: (URL) async throws -> Value) async throws -> Value {
        let directory = FileManager.default.temporaryDirectory.appending(path: "trove-u23-cli-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await operation(directory)
    }

    private static func process(
        _ executable: URL, _ args: [String], bearer: String?, output: URL?, directory: URL? = nil
    ) async throws {
        let child = Process()
        child.executableURL = executable
        child.arguments = args
        child.currentDirectoryURL = directory
        child.standardError = bearer == nil ? FileHandle.standardError : FileHandle.nullDevice
        let input = bearer.map { _ in Pipe() }
        child.standardInput = input as Any? ?? FileHandle.nullDevice
        let out = try output.map { url in
            try #require(FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]))
            return try FileHandle(forWritingTo: url)
        }
        defer { try? out?.close() }
        child.standardOutput = out ?? FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            child.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
            do {
                try child.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            if let bearer, let input {
                try? input.fileHandleForWriting.write(contentsOf: Data((bearer + "\n").utf8))
                try? input.fileHandleForWriting.close()
            }
        }
        try #require(status == 0, "Synthetic study CLI or archive verifier exited with status \(status)")
    }

    static func drainReceipts(output: URL) async throws -> String {
        let path = try #require(Environment.get("TROVE_TEST_DRAIN_SERVER_PATH"))
        try #require(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path))
        try await process(
            URL(fileURLWithPath: path), ["drain-task-observations", "--limit", "1", "--seconds", "300"], bearer: nil, output: output
        )
        return try String(contentsOf: output, encoding: .utf8)
    }

    func publish(_ study: UUID, revision: UUID, candidate: UUID, bearer: String) async throws {
        try await Self.withOutputDirectory { directory in
            let output = directory.appending(path: "publication.json")
            let command = ["study", "publish", study.uuidString, "--revision", revision.uuidString, "--validation", candidate.uuidString]
            try await run(command, bearer: bearer, output: output)
            let receipt = try Self.receipt(Components.Schemas.PublishedStudyResponse.self, at: output)
            try #require(UUID(uuidString: receipt.studyId) == study && UUID(uuidString: receipt.id) == candidate)
        }
    }

    func capture(_ study: UUID, request: UUID, bearer: String) async throws -> String {
        try await Self.withOutputDirectory { directory in
            let output = directory.appending(path: "capture.json")
            try await export(["create", "--request-id", request.uuidString, "--queue-only"], study: study, bearer: bearer, output: output)
            let receipt = try Self.receipt(Components.Schemas.FrozenExport.self, at: output)
            try #require(UUID(uuidString: receipt.studyId) == study && receipt.status == .queued)
            try #require(UUID(uuidString: receipt.id) != nil)
            return "\(apiBasePath)/studies/\(study)/exports/\(receipt.id)"
        }
    }

    func verify(
        _ study: UUID,
        request: UUID,
        exportID: String,
        bearer: String,
        homeVitals: Data? = nil,
        homeVitalsReceiptOnly: Bool = false,
        completions: [AcceptedCompletion]? = nil, // swiftlint:disable:this discouraged_optional_collection
        sourceVersions: SourceVersions? = nil
    ) async throws {
        try await Self.withOutputDirectory { directory in
            let output = directory.appending(path: "ready.json")
            let archive = directory.appending(path: "study.tar")
            let replay = directory.appending(path: "replay.tar")
            let questionnaire = directory.appending(path: "instrument.json")
            try await export(["create", "--request-id", request.uuidString], study: study, bearer: bearer, output: output)
            let receipt = try Self.receipt(Components.Schemas.FrozenExport.self, at: output)
            try #require(UUID(uuidString: receipt.studyId) == study && receipt.id == exportID && receipt.status == .ready)
            try await export(["download", exportID], study: study, bearer: bearer, output: archive)
            try await export(["download", exportID], study: study, bearer: bearer, output: replay)
            try QuestionnaireResponseValidationTests.questionnaire().write(to: questionnaire)

            let repo = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { location, _ in location.deletingLastPathComponent() }
            let verifier = repo.appending(path: "TroveiOS/scripts/verify-synthetic-study-export.py")
            var arguments = ["python3", verifier.path, output.path, archive.path, replay.path, questionnaire.path]
            if let homeVitals {
                let instrument = directory.appending(path: "home-vitals.json")
                try homeVitals.write(to: instrument)
                arguments += ["--home-vitals", instrument.path]
            }
            if homeVitalsReceiptOnly { arguments.append("--home-vitals-receipt-only") }
            if let completions {
                let expected = directory.appending(path: "accepted-completions.json")
                try JSONEncoder().encode(completions).write(to: expected)
                arguments += ["--accepted-completions", expected.path]
            }
            if let sourceVersions {
                let expected = directory.appending(path: "source-versions.json")
                try JSONEncoder().encode(sourceVersions).write(to: expected)
                arguments += ["--source-versions", expected.path]
            }
            try await Self.process(
                URL(fileURLWithPath: "/usr/bin/env"),
                arguments,
                bearer: nil,
                output: nil
            )
        }
    }

    /// Downloads a ready export again, for example from a restarted server.
    func download(_ export: Components.Schemas.FrozenExport, bearer: String) async throws -> Data {
        try await Self.withOutputDirectory { directory in
            let archive = directory.appending(path: "study.tar")
            try await self.export(["download", export.id], study: #require(UUID(uuidString: export.studyId)), bearer: bearer, output: archive)
            return try Data(contentsOf: archive)
        }
    }

    private func export(_ args: [String], study: UUID, bearer: String, output: URL) async throws {
        try await run(["export"] + args + ["--study", study.uuidString], bearer: bearer, output: output)
    }

    private func run(_ args: [String], bearer: String, output: URL) async throws {
        let connection = [
            "--server", "http://127.0.0.1:\(port)/\(apiBasePath)",
            "--allow-insecure-loopback", "--token-stdin"
        ]
        try await Self.process(executable, args + connection, bearer: bearer, output: output)
    }

    func verifyDocumentAuthoring(
        in repository: URL, fingerprint: String, bearer: String, target: (study: UUID, component: UUID)? = nil
    ) async throws {
        try await Self.withOutputDirectory { directory in
            let output = directory.appending(path: "authoring.txt")
            let existing = target.map { ["--existing-study", $0.study.uuidString, $0.component.uuidString] } ?? []
            try await Self.process(
                URL(filePath: "/usr/bin/env"),
                [
                    "SERVER_URL=http://127.0.0.1:\(port)/\(apiBasePath)", "AUTHORING_EXTRACTOR_SHA256=\(fingerprint)",
                    "/bin/bash", "TroveInfrastructure/authoring/verify-stack.sh", executable.path, "--token-stdin"
                ] + existing,
                bearer: bearer,
                output: output,
                directory: repository
            )
            let transcript = try String(contentsOf: output, encoding: .utf8)
            try #require(transcript.contains("a stale apply returned 412"))
        }
    }
}
