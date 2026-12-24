// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import Vapor


enum HostedAuthoringLoopback {
    static func checkResponse(reportsUsage: Bool = true) -> Response {
        let usage = reportsUsage ? #","usage":{"input_tokens":16,"output_tokens":1}"# : ""
        let events = """
            data: {"type":"response.created","response":{"id":"check","status":"in_progress"}}

            data: {"type":"response.output_text.delta","delta":"OK"}

            data: {"type":"response.output_text.done"}

            data: {"type":"response.completed","response":{"id":"check","status":"completed"\(usage)}}


            """
        return Response(headers: ["Content-Type": "text/event-stream"], body: .init(string: events))
    }

    static func withProvider(
        configure: (Application) -> Void,
        test: (Application, URL, OutboundTransportConfiguration) async throws -> Void
    ) async throws {
        let certificates = try TransportCertificates()
        let authority = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: authority) }
        try certificates.authority.write(to: authority)
        let policy = try OutboundTransportConfiguration(environment: .production, certificateAuthorityFile: authority.path)
        let provider = try await TestApp.makeApplication()
        provider.http.server.configuration.supportVersions = [.one]
        provider.http.server.configuration.tlsConfiguration = certificates.server
        configure(provider)
        let server = provider.server
        do {
            try await server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(provider.http.server.shared.localAddress?.port)
            let url = try #require(URL(string: "https://127.0.0.1:\(port)/v1"))
            try await test(provider, url, policy)
        } catch {
            await server.shutdown()
            try? await provider.asyncShutdown()
            throw error
        }
        await server.shutdown()
        try await provider.asyncShutdown()
    }
}
