//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

#if os(macOS)
import Foundation
import Testing


@testable import TroveCLI


extension LoginTests {
    private static func runProcessWaiter(_ run: UUID, logout: Bool) async throws {
        let store = processStore(run)
        let key = processKey(run)
        let marker = directory(run).appending(path: "observed")
        let old = try store.load(key)
        let observed = ObservedStore(base: store) { try Data().write(to: marker) }
        let credentials = SessionCredentials(store: observed, http: URLSessionIdentityHTTP())
        if logout {
            // Logout reads only under the account lock; it signals before queueing behind the refresh.
            try Data().write(to: marker)
            let result = try await credentials.logout(key)
            guard result?.revoked == true, result?.session?.refreshToken != old?.refreshToken else {
                throw CLIError.revocationFailed
            }
        } else {
            let value = try await credentials.accessToken(for: key)
            let current = try store.load(key)
            guard current?.accessToken == value, value != old?.accessToken else {
                throw CLIError.loginFailed
            }
        }
    }

    private static func processStore(_ run: UUID) -> KeychainCredentialStore {
        KeychainCredentialStore(service: "Trove CLI Process Tests " + run.uuidString)
    }

    private static func processKey(_ run: UUID) -> SessionKey {
        SessionKey(server: server.appendingPathComponent(run.uuidString), client: .interactive)
    }

    private static func directory(_ run: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trove-provider-" + run.uuidString)
    }

    private static func waitForFile(_ file: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: file.path) {
            guard ContinuousClock.now < deadline else { throw CLIError.loginTimedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func storedSession(issuer: URL, key: SessionKey) -> StoredSession {
        let provider = IdentityProvider(
            issuer: issuer,
            authorizationEndpoint: issuer.appending(path: "authorize"),
            tokenEndpoint: issuer.appending(path: "token"),
            revocationEndpoint: issuer.appending(path: "revoke")
        )
        return StoredSession(
            provider: provider,
            client: key.client.rawValue,
            accessToken: UUID().uuidString,
            accessTokenExpiresAt: .now,
            refreshToken: UUID().uuidString,
            refreshTokenExpiresAt: nil
        )
    }

    @Test(arguments: [true, false])
    func anotherProcessWaitsForTheRefreshAndUsesItsRotation(logout: Bool) async throws {
        let run = UUID()
        let parentPID = ProcessInfo.processInfo.processIdentifier
        let store = Self.processStore(run)
        let key = Self.processKey(run)
        let directory = Self.directory(run)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try #require(Bundle.module.url(forResource: "credential-provider", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", fixture.path, directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let child = try ChildProcess(launching: process)
        defer { child.stop() }
        let portFile = directory.appending(path: "port")
        try await Self.waitForFile(portFile)
        let port = try #require(UInt16(String(contentsOf: portFile, encoding: .utf8)))
        let issuer = try #require(URL(string: "http://127.0.0.1:\(port)"))
        try store.save(Self.storedSession(issuer: issuer, key: key), for: key)
        defer { _ = try? store.delete(key) }
        let http = URLSessionIdentityHTTP()
        async let refresh = SessionCredentials(store: store, http: http).accessToken(for: key)
        try await Self.waitForFile(directory.appending(path: "refreshing"))
        _ = await #expect(processExitsWith: .success) { [run = run as UUID, logout, parentPID = parentPID as Int32] in
            guard ProcessInfo.processInfo.processIdentifier != parentPID else { throw CLIError.loginFailed }
            try await LoginTests.runProcessWaiter(run, logout: logout)
        }
        let value = try await refresh
        let current = try store.load(key)
        let expectedState = logout ? current == nil : current?.accessToken == value
        let (status, data) = try await http.get(issuer.appending(path: "counts"))
        let counts = try JSONDecoder().decode([String: Int].self, from: data)
        #expect(status == 200 && expectedState)
        #expect(counts == ["refreshes": 1, "revocations": logout ? 1 : 0])
    }
}
#endif
