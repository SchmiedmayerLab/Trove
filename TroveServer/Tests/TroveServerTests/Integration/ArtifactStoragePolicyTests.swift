//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOPosix
import OpenAPIRuntime
import SotoS3
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct ArtifactStoragePolicyTests {
    private final class VersioningTransport: AWSHTTPClient {
        let state = Mutex((headStatus: HTTPResponseStatus.ok, versioning: String?.none, methods: [HTTPMethod]()))

        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            let (headStatus, versioning) = state.withLock {
                $0.methods.append(request.method)
                return ($0.headStatus, $0.versioning)
            }
            if request.method == .HEAD {
                return .init(status: headStatus, headers: [:])
            }
            guard request.method == .GET, request.url.query?.hasPrefix("versioning") == true else {
                return .init(status: .ok, headers: [:])
            }
            if versioning == "Denied" {
                let xml = "<Error><Code>AccessDenied</Code><Message>Denied</Message></Error>"
                return .init(status: .forbidden, headers: ["Content-Type": "application/xml"], body: .init(bytes: xml.utf8))
            }
            let status = versioning.map { "<Status>\($0)</Status>" } ?? ""
            let xml = "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(status)</VersioningConfiguration>"
            return .init(status: .ok, headers: ["Content-Type": "application/xml"], body: .init(bytes: xml.utf8))
        }
    }

    @Test
    func managedBucketMustAlreadyExist() async throws {
        let transport = VersioningTransport()
        transport.state.withLock { $0.headStatus = .notFound }

        try await withProvider(transport: transport, endpoint: nil) { provider in
            await #expect { try await provider.ensureBucketExists() } throws: { error in
                (error as? any AWSErrorType)?.context?.responseCode == .notFound
            }
            #expect(transport.state.withLock { $0.methods } == [.HEAD])
        }
    }

    @Test
    func compatibleStorageCreatesMissingBucket() async throws {
        let transport = VersioningTransport()
        transport.state.withLock { $0.headStatus = .notFound }

        try await withProvider(transport: transport, endpoint: "http://127.0.0.1:1") { provider in
            try await provider.ensureBucketExists()
            #expect(transport.state.withLock { $0.methods } == [.HEAD, .PUT])
        }
    }

    @Test
    func neverVersionedManagedBucketPermitsUploadAndDelete() async throws {
        let transport = VersioningTransport()

        try await withProvider(transport: transport, endpoint: nil) { provider in
            try await provider.upload(body: HTTPBody("synthetic"), key: "artifact", contentType: "text/plain")
            #expect(transport.state.withLock { $0.methods } == [.GET, .PUT])

            try await provider.delete(key: "artifact")
            #expect(transport.state.withLock { $0.methods } == [.GET, .PUT, .GET, .DELETE])
        }
    }

    @Test(arguments: ["Enabled", "Suspended", "Denied"])
    func changedVersioningAfterStartupPreventsAWSUpload(versioning: String) async throws {
        let transport = VersioningTransport()
        try await withProvider(transport: transport, endpoint: nil) { provider in
            try await provider.ensureBucketExists()
            #expect(transport.state.withLock { $0.methods } == [.HEAD, .GET])
            transport.state.withLock { $0.versioning = versioning }

            await #expect {
                try await provider.upload(body: HTTPBody("synthetic"), key: "unused", contentType: "text/plain")
            } throws: { error in
                versioning == "Denied" || (error as? TroveServer.ServerError)?.status.code == 409
            }
            #expect(transport.state.withLock { $0.methods } == [.HEAD, .GET, .GET])
        }
    }

    @Test
    func compatibleUploadDoesNotCheckVersioning() async throws {
        let transport = VersioningTransport()
        transport.state.withLock { $0.versioning = "Enabled" }
        try await withProvider(transport: transport, endpoint: "http://127.0.0.1:1") { provider in
            try await provider.upload(body: HTTPBody("synthetic"), key: "artifact", contentType: "text/plain")
            #expect(transport.state.withLock { $0.methods } == [.PUT])
        }
    }

    @Test(arguments: ["Enabled", "Suspended", "Denied"])
    func unsafeOrUnknownVersioningCannotReachDelete(versioning: String) async throws {
        let requests = Mutex((versioning: 0, deletion: 0))
        let app = try await TestApp.makeApplication()
        app.get("fixture") { _ in
            requests.withLock { $0.versioning += 1 }
            let xml = versioning == "Denied"
                ? "<Error><Code>AccessDenied</Code><Message>Denied</Message></Error>"
                : "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>\(versioning)</Status></VersioningConfiguration>"
            return Response(
                status: versioning == "Denied" ? .forbidden : .ok,
                headers: ["Content-Type": "application/xml"],
                body: .init(string: xml)
            )
        }
        app.delete("fixture", "unused") { _ in
            requests.withLock { $0.deletion += 1 }
            return Response(status: .noContent)
        }
        let server = app.server
        var provider: S3ObjectStorageProvider?
        do {
            try await server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let configured = try S3ObjectStorageProvider(application: app, config: .init(
                endpoint: "http://127.0.0.1:\(port)",
                accessKeyId: "synthetic-key",
                secretAccessKey: "synthetic-secret",
                bucket: "fixture",
                region: "us-east-1"
            ))
            provider = configured
            do {
                try await configured.delete(key: "unused")
                Issue.record("Unsafe or unknown bucket versioning permitted deletion")
            } catch {
                if versioning != "Denied" {
                    #expect((error as? TroveServer.ServerError)?.status.code == 409)
                }
            }
            #expect(requests.withLock { $0.versioning } == 1)
            #expect(requests.withLock { $0.deletion } == 0)
            try await configured.shutdown()
            provider = nil
            await server.shutdown()
            try await app.asyncShutdown()
        } catch {
            try? await provider?.shutdown()
            await server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func withProvider(
        transport: VersioningTransport,
        endpoint: String?,
        test: (S3ObjectStorageProvider) async throws -> Void
    ) async throws {
        let provider = S3ObjectStorageProvider(
            eventLoop: MultiThreadedEventLoopGroup.singleton.next(),
            bucket: "fixture",
            region: .useast1,
            endpoint: endpoint,
            credentials: .static(accessKeyId: "synthetic-key", secretAccessKey: "synthetic-secret"),
            httpClient: transport
        )
        do {
            try await test(provider)
        } catch {
            try? await provider.shutdown()
            throw error
        }
        try await provider.shutdown()
    }
}
