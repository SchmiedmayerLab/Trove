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


extension CredentialKeychainTests {
    private enum FixtureFailure: Error, CustomStringConvertible {
        case timeout(marker: String)
        case exited(status: Int32, marker: String)

        var description: String {
            switch self {
            case .timeout(let marker):
                "Credential provider did not write the \(marker) marker within 15 seconds."
            case let .exited(status, marker):
                "Credential provider exited with status \(status) before writing the \(marker) marker."
            }
        }
    }

    private static func runProcessWaiter(_ run: UUID, keychainPath: String, logout: Bool) async throws {
        let store = try CredentialTestKeychain.reopen(keychainPath)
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

    private static func expectProcessWaiter(_ run: UUID, path: String, logout: Bool) async {
        let pid = ProcessInfo.processInfo.processIdentifier
        _ = await #expect(processExitsWith: .success) { [run = run as UUID, path = path as String, logout = logout as Bool, pid = pid as Int32] in
            guard ProcessInfo.processInfo.processIdentifier != pid else { throw CLIError.loginFailed }
            try await CredentialKeychainTests.runProcessWaiter(run, keychainPath: path, logout: logout)
        }
    }

    private static func processKey(_ run: UUID) -> SessionKey {
        SessionKey(server: LoginTests.server.appendingPathComponent(run.uuidString), client: .interactive)
    }

    private static func directory(_ run: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trove-provider-" + run.uuidString)
    }

    private static func waitForFile(_ file: URL, provider: Process) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: file.path) {
            guard provider.isRunning else {
                throw FixtureFailure.exited(status: provider.terminationStatus, marker: file.lastPathComponent)
            }
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timeout(marker: file.lastPathComponent) }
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
        let keychain = try CredentialTestKeychain()
        defer { keychain.remove() }
        let store = keychain.store
        let keychainPath = keychain.path
        let key = Self.processKey(run)
        let directory = Self.directory(run)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try #require(Bundle.module.url(forResource: "credential-provider", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", fixture.path, directory.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        let child = try ChildProcess(launching: process)
        defer { child.stop() }
        let portFile = directory.appending(path: "port")
        try await Self.waitForFile(portFile, provider: process)
        let port = try #require(UInt16(String(contentsOf: portFile, encoding: .utf8)))
        let issuer = try #require(URL(string: "http://127.0.0.1:\(port)"))
        try store.save(Self.storedSession(issuer: issuer, key: key), for: key)
        let http = URLSessionIdentityHTTP()
        let value = try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try await SessionCredentials(store: store, http: http).accessToken(for: key)
            }
            group.addTask {
                try await Self.waitForFile(directory.appending(path: "refreshing"), provider: process)
                await Self.expectProcessWaiter(run, path: keychainPath, logout: logout)
                return nil
            }
            var refreshed: String?
            // Observe errors from either task as soon as they occur.
            for try await result in group {
                if let result {
                    refreshed = result
                }
            }
            return try #require(refreshed)
        }
        let current = try store.load(key)
        let expectedState = logout ? current == nil : current?.accessToken == value
        let (status, data) = try await http.get(issuer.appending(path: "counts"))
        let counts = try JSONDecoder().decode([String: Int].self, from: data)
        #expect(status == 200 && expectedState)
        #expect(counts == ["refreshes": 1, "revocations": logout ? 1 : 0])
    }
}
#endif
