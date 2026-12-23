// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import GroveLLM
import SQLKit
import Synchronization
import Testing
@testable import TroveServer


extension InferenceConnectionCheckDispatchTests {
    actor Store {
        let secretID: String
        private var versions: [Data] = []
        private(set) var reads: [String] = []

        init(secretID: String = "check-fixture") {
            self.secretID = secretID
        }

        func respond(_ method: ManagedInferenceCredentialStore.Method, _ url: URL, _ body: Data?) throws -> Data {
            let resource = "projects/1/secrets/\(secretID)"
            switch method {
            case .post:
                let body = try #require(body)
                versions.append(body)
                return Data("""
                    {"name":"\(resource)/versions/\(versions.count)","state":"ENABLED"}
                    """.utf8)
            case .get:
                let name = url.path().replacingOccurrences(of: "/v1/", with: "").replacingOccurrences(of: ":access", with: "")
                reads.append(name)
                let version = try #require(Int(name.split(separator: "/").last ?? ""))
                let body = try #require(versions.indices.contains(version - 1) ? versions[version - 1] : nil)
                var response = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                response["name"] = name
                return try JSONSerialization.data(withJSONObject: response)
            }
        }
    }

    private final class Session: LLMGenerationSession {
        @MainActor var context: LLMContext = []
        @MainActor var state: LLMState = .ready
        let observe: @Sendable () async throws -> Void
        let complete: Bool
        let inputTokens: Int
        let outputTokens: Int?
        let afterUsage: InferenceCheckCancellationBarrier?

        init(
            complete: Bool,
            inputTokens: Int,
            outputTokens: Int?,
            afterUsage: InferenceCheckCancellationBarrier?,
            observe: @escaping @Sendable () async throws -> Void
        ) {
            self.outputTokens = outputTokens
            self.inputTokens = inputTokens
            self.complete = complete
            self.afterUsage = afterUsage
            self.observe = observe
        }

        func generateEvents() async throws -> AsyncThrowingStream<LLMGenerationEvent, any Error> {
            try await observe()
            let usage = LLMTokenUsage(inputTokens: inputTokens, outputTokens: outputTokens)
            var request = LLMRequestResult(request: 1, attempt: 1, status: .completed)
            request.usage = usage
            if let afterUsage {
                var events: [LLMGenerationEvent] = [.textDelta("OK"), .requestFinished(request)]
                if complete {
                    events.append(.finished(.init(status: .completed, attempts: 1, usage: usage)))
                }
                let iterator = Mutex(events.makeIterator())
                return AsyncThrowingStream(unfolding: {
                    if let event = iterator.withLock({ $0.next() }) {
                        return event
                    }
                    // The next pull proves the check consumed the usage before cancellation.
                    await afterUsage.pause()
                    try Task.checkCancellation()
                    return nil
                })
            }
            return AsyncThrowingStream { continuation in
                continuation.yield(.textDelta("OK"))
                if complete {
                    continuation.yield(.requestFinished(request))
                    continuation.yield(.finished(.init(status: .completed, attempts: 1, usage: usage)))
                }
                continuation.finish()
            }
        }

        func generate() async throws -> AsyncThrowingStream<String, any Error> {
            Issue.record("Expected generation events")
            return AsyncThrowingStream { $0.finish() }
        }

        func cancel() {}
    }

    static func actor(expiresAt: Date = .distantFuture) -> AuthContext {
        .init(
            issuer: "https://identity.example/realm",
            subject: "check-operator",
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: "participant",
            isTeamMember: true,
            tokenExpiresAt: expiresAt
        )
    }

    /// The operator, the acting subject and the service test actors administer the team of the check.
    private static func grantCheckTeam(_ group: UUID, actorSubject: String, on database: any Database) async throws {
        let team = try #require(try await Group.find(group, on: database))
        let operatorIdentity = actor().auditContext.actor
        for subject in Set([operatorIdentity.subject, actorSubject]) {
            try await TeamFixtures.grant(["/\(team.name)/admin"], on: database, to: subject, issuer: operatorIdentity.issuer)
        }
        try await InferenceConnectionServiceTests.grantActors(on: database, team: "/\(team.name)")
    }

    static func service(
        database: any Database,
        store: Store,
        group: UUID,
        complete: Bool,
        inputTokens: Int = 12,
        outputTokens: Int? = 1,
        routeID: String = "registered",
        actorSubject: String = "check-operator",
        allowanceID: String = "check-pool",
        afterUsage: InferenceCheckCancellationBarrier? = nil,
        platformCredentialVault: InferenceConnectionService.Route.PlatformCredentialVault? = nil,
        beforeRead: @escaping @Sendable () async throws -> Void = {},
        beforeCheckDispatch: @escaping @Sendable () async throws -> Void = {},
        duringCheck: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> InferenceConnectionService {
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let resource = try ManagedInferenceCredentialStore.Resource(projectNumber: 1, secretID: store.secretID)
        let digest = String(repeating: "a", count: 64)
        try await seedRegistration(routeID: routeID, digest: digest, allowanceID: allowanceID, on: database)
        let credentials = Self.credentials(resource: resource, encryption: encryption, store: store, beforeRead: beforeRead)
        let registered = InferenceConnectionService.Route(
            generation: 1,
            revision: "reviewed-check",
            evidenceSHA256: digest,
            makeCheckSession: { credential, cap, authorize in
                #expect(credential == Data("active-check-fixture".utf8) && cap == 8)
                let session = Session(complete: complete, inputTokens: inputTokens, outputTokens: outputTokens, afterUsage: afterUsage) {
                    try await beforeCheckDispatch()
                    try await authorize {}
                    let sql = try #require(database as? any SQLDatabase)
                    let result = try await sql.raw("""
                        SELECT audit.actor_subject, audit.group_id, attempt.route_generation, attempt.route_revision,
                            attempt.evidence_sha256, attempt.upstream_allowance_id
                        FROM inference_connection_check_attempts attempt JOIN audit_events audit ON audit.id = attempt.audit_id
                        WHERE attempt.settled_at IS NULL AND audit.action = 'inference.connection.check.intent'
                            AND attempt.route_id = \(bind: routeID)
                        """)
                        .first()
                    let row = try #require(result)
                    #expect(try row.decode(column: "actor_subject", as: String.self) == actorSubject)
                    #expect(try row.decode(column: "group_id", as: UUID.self) == group)
                    #expect(try row.decode(column: "route_generation", as: Int64.self) == 1)
                    #expect(try row.decode(column: "route_revision", as: String.self) == "reviewed-check")
                    #expect(try row.decode(column: "evidence_sha256", as: String.self) == digest)
                    #expect(try row.decode(column: "upstream_allowance_id", as: String.self) == allowanceID)
                    try await duringCheck()
                }
                return .init(session, terminalUsage: { $0.usage })
            },
            platformCredentialVault: platformCredentialVault,
            credentialStore: credentials
        )
        try await grantCheckTeam(group, actorSubject: actorSubject, on: database)
        let authority = GrantorAuthorityProvider { identity in
            .init(issuer: identity.issuer, subject: identity.subject, enabled: true)
        }
        return InferenceConnectionService(
            database: database,
            authorization: .init(grantorAuthority: authority),
            routes: [Data(routeID.utf8): registered]
        )
    }

    private static func credentials(
        resource: ManagedInferenceCredentialStore.Resource,
        encryption: CredentialEncryption,
        store: Store,
        beforeRead: @escaping @Sendable () async throws -> Void
    ) -> InferenceConnectionService.Route.CredentialStore {
        { _, _ in
            ManagedInferenceCredentialStore(resource: resource, encryption: encryption) { method, url, body in
                if method == .get { try await beforeRead() }
                let response: ManagedInferenceCredentialStore.Send = { try await store.respond(method, url, body) }
                let start: ManagedInferenceCredentialStore.Start = { .init(response: response, cancel: {}) }
                return method == .get ? .read(start) : .write(start)
            }
        }
    }

    private static func seedRegistration(
        routeID: String, digest: String, allowanceID: String, on database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("""
            INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
            VALUES (\(bind: UUID()), \(bind: routeID), 1, 'reviewed-check', \(bind: digest), \(bind: allowanceID))
            """)
            .run()
        try await sql.raw("""
            INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output)
            VALUES (\(bind: allowanceID), 10000, 1000)
            ON CONFLICT (id) DO NOTHING
            """)
            .run()
    }
}
