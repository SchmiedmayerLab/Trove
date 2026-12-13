//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import _NIOFileSystem
import Foundation
import NIOPosix
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct S3WorkloadIdentityTests {
    private static func checkWorkloadIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let tokenPath = directory.appendingPathComponent("missing-token").path
        let role = "arn:aws:iam::000000000000:role/synthetic-workload"
        for key in ["AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_ENDPOINT_URL_S3"] {
            try #require(unsetenv(key) == 0)
        }
        try #require(setenv("AWS_ROLE_ARN", role, 1) == 0)
        try #require(setenv("AWS_WEB_IDENTITY_TOKEN_FILE", tokenPath, 1) == 0)

        let configuration = try S3ObjectStorageConfiguration(environment: [
            "S3_BUCKET": "synthetic-bucket", "S3_REGION": "us-east-1", "S3_AUTH_MODE": "aws-web-identity",
            "AWS_ROLE_ARN": role, "AWS_WEB_IDENTITY_TOKEN_FILE": tokenPath
        ])

        // The HTTP client inherits this proxy. Count and close even raw connections before they can be forwarded.
        let connections = Mutex(0)
        let proxy = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                connections.withLock { $0 += 1 }
                return channel.close()
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { proxy.close(promise: nil) }
        let port = try #require(proxy.localAddress?.port)

        let app = try await TestApp.makeApplication()
        app.http.client.configuration.proxy = .server(host: "127.0.0.1", port: port)
        do {
            try await checkInitializer(application: app, configuration: configuration, port: port)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        try #require(connections.withLock { $0 } == 0)
    }

    private static func checkInitializer(application: Application, configuration: S3ObjectStorageConfiguration, port: Int) async throws {
        let provider = try S3ObjectStorageProvider(application: application, config: configuration)
        do {
            let error = try await #require(throws: FileSystemError.self) {
                try await provider.ensureBucketExists()
            }
            try #require(error.code == .notFound)
        } catch {
            try? await provider.shutdown()
            throw error
        }
        try await provider.shutdown()

        // Set the override after parsing the configuration so this exercises the initializer's runtime guard.
        try #require(setenv("AWS_ENDPOINT_URL_STS", "http://127.0.0.1:\(port)", 1) == 0)
        try await #require(throws: S3ObjectStorageConfiguration.Failure.invalidConfiguration) {
            let unexpectedProvider = try S3ObjectStorageProvider(application: application, config: configuration)
            try await unexpectedProvider.shutdown()
        }
    }

    @Test
    func missingTokenAndRuntimeEndpointOverrideFailBeforeNetworkAccess() async throws {
        // Soto and the runtime guard both read the process environment. The child owns those mutations.
        try await #require(processExitsWith: .success) {
            try await S3WorkloadIdentityTests.checkWorkloadIdentity()
        }
    }
}
