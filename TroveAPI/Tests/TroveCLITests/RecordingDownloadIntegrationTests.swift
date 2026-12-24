//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

// The CLI loopback server uses desktop subprocess APIs.
#if os(macOS) || os(Linux)

import Crypto
import Foundation
import OpenAPIRuntime
import Testing
@testable import TroveCLI


private final class RecordingServer {
    struct TransferEvent: Decodable {
        enum State: String, Decodable, Equatable {
            case blocked, completed, peerClosed, failed
        }

        let state: State
        let sent: Int
        let resumeOffsets: [Int]
    }

    enum BackpressureError: Error, Equatable {
        case terminal(TransferEvent.State)
        case outsideByteRange(Int)
    }

    let directory: URL
    let port: String
    private let process: ChildProcess

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", "-u", try #require(Bundle.module.url(forResource: "recording-server", withExtension: "py")).path,
            directory.appendingPathComponent("requests.jsonl").path
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        var child: ChildProcess?
        do {
            let launched = try ChildProcess(launching: process)
            child = launched
            var line = Data()
            while let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
                line.append(byte)
            }
            let port = try #require(String(data: line, encoding: .utf8))
            #expect(Int(port) != nil)
            self.directory = directory
            self.port = port
            self.process = launched
        } catch {
            child?.stop()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func options(mode: String) throws -> ConnectionOptions {
        let token = directory.appendingPathComponent("token")
        try Data("synthetic-test-credential".utf8).write(to: token)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
        return try ConnectionOptions.parse([
            "--server", "http://127.0.0.1:\(port)/\(mode)", "--allow-insecure-loopback", "--token-file", token.path
        ])
    }

    func entries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func log() throws -> String {
        try String(contentsOf: directory.appendingPathComponent("requests.jsonl"), encoding: .utf8)
    }

    private func transferEvents() throws -> [TransferEvent] {
        let data = try Data(contentsOf: directory.appendingPathComponent("transfer.jsonl"))
        // The writer flushes each observation as a newline-terminated JSON object.
        return try data.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().map {
            try JSONDecoder().decode(TransferEvent.self, from: $0)
        }
    }

    func waitForPausedTransfer(
        sentWithin bounds: ClosedRange<Int>,
        probeWhilePaused: () async throws -> Void = {}
    ) async throws -> TransferEvent {
        let observed = try transferEvents().count
        try await probeWhilePaused()
        let stalledAfter = try transferEvents().count
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            let events = try transferEvents()
            if let terminal = events.last, terminal.state != .blocked {
                throw BackpressureError.terminal(terminal.state)
            }
            if let last = events.dropFirst(observed).last {
                guard bounds.contains(last.sent) else {
                    throw BackpressureError.outsideByteRange(last.sent)
                }
                // Five consecutive 150 ms send timeouts at the same offset establish a stall.
                // Count stalls after the probe stopped pulling, and check the byte bound from pause entry.
                let stalls = events.dropFirst(stalledAfter).suffix(5)
                if stalls.count == 5 && stalls.allSatisfy({ $0.sent == last.sent && $0.state == .blocked }) {
                    return last
                }
            }
            try #require(ContinuousClock.now < deadline, "Timed out waiting for sustained backpressure")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func markConsumerResumed(after pause: Int) throws {
        try Data().write(to: directory.appendingPathComponent("consumer-resumed-\(pause)"), options: .withoutOverwriting)
    }

    func terminalTransfer(_ expected: TransferEvent.State) async throws -> TransferEvent {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            if let last = try transferEvents().last, last.state != .blocked {
                try #require(last.state == expected, "Producer reported \(last.state) after \(last.sent) bytes")
                return last
            }
            try #require(ContinuousClock.now < deadline, "Timed out waiting for producer state \(expected)")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    deinit {
        process.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}


/// Forwards the network prefix and cancels on the first pull after the full prefix was written.
private struct CancelAfterStaging: AsyncSequence, Sendable {
    struct Iterator: AsyncIteratorProtocol {
        var upstream: HTTPBody.Iterator
        let directory: URL
        var delivered = 0

        mutating func next() async throws -> HTTPBody.Element? {
            if delivered == CancelAfterStaging.prefixByteCount {
                try verifyStaging()
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let next = try await upstream.next()
            try Task.checkCancellation()
            let chunk = try #require(next, "Producer ended before the full prefix was staged")
            try #require(chunk.count <= CancelAfterStaging.prefixByteCount - delivered, "Producer exceeded the fixture prefix")
            delivered += chunk.count
            return chunk
        }

        private func verifyStaging() throws {
            let folders = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasPrefix(".trove-recording-") }
            try #require(folders.count == 1)
            let folder = try #require(folders.first)
            let content = directory.appendingPathComponent(folder).appendingPathComponent("content")
            // The next pull can only follow the write of the bytes returned by the previous pull.
            let size = try content.resourceValues(forKeys: [.fileSizeKey]).fileSize
            try #require(size == CancelAfterStaging.prefixByteCount, "Staging size differs from the fixture prefix")
            let row = "1,2\n"
            let expected = Data(String(repeating: row, count: CancelAfterStaging.prefixByteCount / row.utf8.count).utf8)
            try #require(try Data(contentsOf: content) == expected, "Staged bytes differ from the fixture prefix")
            let transfer = directory.appendingPathComponent("transfer.jsonl")
            try #require(try Data(contentsOf: transfer).isEmpty, "Producer closed before cancellation")
        }
    }

    static let prefixByteCount = 64 * 1024

    let body: HTTPBody
    let directory: URL

    func makeAsyncIterator() -> Iterator {
        Iterator(upstream: body.makeAsyncIterator(), directory: directory)
    }
}


struct RecordingDownloadIntegrationTests {
    private static let mebibyte = 1024 * 1024
    private static let largeBodySize = 128 * mebibyte
    private static let maximumReadAhead = 32 * mebibyte
    private static let secondPauseCheckpoint = 48 * mebibyte

    @Test
    func streamsAuthorizedCSVWithoutFollowingRedirects() async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: "small")
        let destination = server.directory.appendingPathComponent("recording.csv")
        try await options.withStreamingClient { client in
            let output = try RecordingOutput(path: destination.path)
            let body = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
            try await output.save(body, maximumByteCount: 1024)
        }
        #expect(try Data(contentsOf: destination) == Data(String(repeating: "1,2\n", count: 256).utf8))
        #expect(try server.log().contains("\"authorized\": true"))
        #expect(try server.log().contains("\"identity_encoding\": true"))
        let redirect = try server.options(mode: "redirect")
        await #expect(throws: CLIError.httpStatus(302)) {
            try await redirect.withStreamingClient { client in
                _ = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
            }
        }
        #expect(try !server.log().contains("/forbidden"))
    }

    /// The commands and the sign-in use URLSession, which follows redirects unless its delegate refuses them.
    @Test
    func urlSessionRequestsRefuseRedirects() async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: "redirect")
        let client = try await options.client()
        await #expect(throws: CLIError.httpStatus(302)) {
            _ = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
        }
        let (status, _) = try await URLSessionIdentityHTTP().get(#require(URL(string: options.server)))
        #expect(status == 302)
        #expect(try !server.log().contains("/forbidden"))
    }

    @Test(.timeLimit(.minutes(2)))
    func pausedConsumerDoesNotBufferCompleteNetworkResponse() async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: "large")
        var resumeBounds: [ClosedRange<Int>] = []
        try await options.withStreamingClient { client in
            let body = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
            var iterator = body.makeAsyncIterator()
            var digest = SHA256()
            var received = 0
            // Each checkpoint is beyond the preceding pause's byte ceiling.
            let checkpoints = [1, Self.secondPauseCheckpoint, 88 * Self.mebibyte]
            for (index, checkpoint) in checkpoints.enumerated() {
                while received < checkpoint {
                    let chunk = try #require(try await iterator.next())
                    try #require(!chunk.isEmpty)
                    received += chunk.count
                    digest.update(data: chunk)
                }
                let limit = checkpoint + Self.maximumReadAhead
                try #require(received <= limit)
                let paused = try await server.waitForPausedTransfer(sentWithin: received...limit)
                // Include the first resumed pull in the recorded producer byte ceiling.
                let resumed = try #require(try await iterator.next())
                try #require(!resumed.isEmpty)
                received += resumed.count
                digest.update(data: resumed)
                try #require(received <= limit)
                resumeBounds.append(max(paused.sent, received)...limit)
                try server.markConsumerResumed(after: index + 1)
            }

            while let chunk = try await iterator.next() {
                received += chunk.count
                digest.update(data: chunk)
            }
            #expect(received == Self.largeBodySize)
            // SHA-256 of the fixture's four CSV bytes repeated through the entire 128 MiB.
            let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
            #expect(checksum == "9a1a7d7a9dcc4e1126f3e40550678e621bbb310c7d7cbb238092d66c92f6aad4")
        }
        let terminal = try await server.terminalTransfer(.completed)
        try #require(terminal.resumeOffsets.count == resumeBounds.count)
        for (offset, bounds) in zip(terminal.resumeOffsets, resumeBounds) {
            #expect(bounds.contains(offset), "Producer reached \(offset) bytes before observing resumed demand")
        }
        #expect(terminal.sent == Self.largeBodySize)
    }

    @Test(.timeLimit(.minutes(2)))
    func eagerReaderIsRejectedAfterARealPause() async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: "large")
        try await options.withStreamingClient { client in
            let body = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
            var iterator = body.makeAsyncIterator()
            let first = try #require(try await iterator.next())
            try #require((1...Self.maximumReadAhead).contains(first.count))
            _ = try await server.waitForPausedTransfer(sentWithin: first.count...Self.maximumReadAhead)
            let resumed = try #require(try await iterator.next())
            try #require(!resumed.isEmpty)
            try server.markConsumerResumed(after: 1)

            var received = first.count + resumed.count
            while received < Self.secondPauseCheckpoint {
                let chunk = try #require(try await iterator.next())
                try #require(!chunk.isEmpty)
                received += chunk.count
            }
            let limit = Self.secondPauseCheckpoint + Self.maximumReadAhead
            try #require(received <= limit)
            do {
                _ = try await server.waitForPausedTransfer(sentWithin: received...limit) {
                    // Continue upstream pulls during the second downstream pause, then stop short of EOF.
                    while received < limit + Self.mebibyte {
                        let chunk = try #require(try await iterator.next())
                        try #require(!chunk.isEmpty)
                        received += chunk.count
                    }
                    try #require(received < Self.largeBodySize)
                }
                Issue.record("Expected the eager reader to exceed the second pause's byte ceiling")
            } catch RecordingServer.BackpressureError.outsideByteRange(let sent) {
                #expect(sent > limit && sent < Self.largeBodySize)
            }
        }
    }

    @Test(arguments: ["large", "unknown"])
    func stopsOversizedNetworkResponsesAndCleansStaging(mode: String) async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: mode)
        await #expect(throws: CLIError.recordingTooLarge) {
            try await options.withStreamingClient { client in
                let output = try RecordingOutput(path: server.directory.appendingPathComponent("output.csv").path)
                let body = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
                if mode == "unknown" {
                    try #require(body.length == .unknown)
                }
                try await output.save(body, maximumByteCount: 64 * 1024)
            }
        }
        #expect(try !server.entries().contains("output.csv"))
        #expect(try !server.entries().contains(where: { $0.hasPrefix(".trove-recording-") }))
    }

    @Test
    func cancelsActiveNetworkDownloadAndCleansStaging() async throws {
        let server = try RecordingServer()
        let options = try server.options(mode: "cancel")
        let destination = server.directory.appendingPathComponent("output.csv")
        let task = Task {
            try await options.withStreamingClient { client in
                let output = try RecordingOutput(path: destination.path)
                let body = try await client.getStudyRecording(UUID(), grant: UUID(), versions: .current)
                let sequence = CancelAfterStaging(body: body, directory: destination.deletingLastPathComponent())
                let observed = HTTPBody(sequence, length: body.length, iterationBehavior: .single)
                try await output.save(observed, maximumByteCount: 16 * 1024 * 1024)
            }
        }
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        try #require(task.isCancelled, "Download ended before the staging checkpoint cancelled it")
        let terminal = try await server.terminalTransfer(.peerClosed)
        #expect(terminal.sent == CancelAfterStaging.prefixByteCount)
        #expect(try !server.entries().contains("output.csv"))
        #expect(try !server.entries().contains(where: { $0.hasPrefix(".trove-recording-") }))
    }
}

#endif
