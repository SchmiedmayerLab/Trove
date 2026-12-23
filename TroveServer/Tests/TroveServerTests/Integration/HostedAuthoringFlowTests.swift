// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct HostedAuthoringFlowTests {
    struct Fixture: Sendable {
        let document: HostedAuthoringInference.Document
        let proposal: String
        var terminalCounters: TerminalCounters = .complete
        let vault = Vault()
    }

    actor Vault {
        private var version: Data?
        private(set) var sends = 0
        private(set) var reads = 0

        func perform(_ method: ManagedInferenceCredentialStore.Method, _ body: Data?, versionName: String) throws -> Data {
            switch method {
            case .post:
                #expect(version == nil)
                version = try #require(body)
                return Data("""
                    {"name":"\(versionName)","state":"ENABLED"}
                    """.utf8)
            case .get:
                reads += 1
                let stored = try #require(version)
                var response = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
                response["name"] = versionName
                return try JSONSerialization.data(withJSONObject: response)
            }
        }

        func countSend() {
            sends += 1
        }
    }

    private struct CountProviderRequests: AsyncMiddleware {
        let vault: Vault

        func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
            await vault.countSend()
            return try await next.respond(to: request)
        }
    }

    private struct ReceivedResponseRequest: Decodable {
        let model: String
        let store: Bool
    }

    static let routeID = "hosted-fixture"
    static let routeRevision = "reviewed-fixture"
    static let memberships = ["/Test Group/admin", "/Test Group/principal-investigator"]
    /// An enabled account. Team roles and grants are read from the database.
    static var authority: GrantorAuthorityProvider {
        .init { actor in
            .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: []
            )
        }
    }

    private static func checkReceivedRequest(_ request: Request, document: HostedAuthoringInference.Document) throws {
        let body = Data(buffer: try #require(request.body.data))
        let envelope = try JSONDecoder().decode(ReceivedResponseRequest.self, from: body)
        #expect(envelope.model == "fixture-model")
        #expect(!envelope.store)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["input"] as? [[String: Any]])
        let files = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "input_file" }
        try #require(files.count == 1)
        #expect(files[0]["filename"] as? String == document.filename)
        let dataURL = try #require(files[0]["file_data"] as? String)
        #expect(dataURL.utf8.elementsEqual("data:\(document.mediaType);base64,\(document.bytes.base64EncodedString())".utf8))
    }

    static func route(
        endpoint: URL, ownerGroupID: UUID, wireBytes: Int = 65_536, supportsAssignment: Bool = false
    ) -> InferenceServingConfiguration.Route {
        .init(
            id: routeID,
            generation: 1,
            revision: routeRevision,
            endpoint: endpoint.absoluteString,
            model: "fixture-model",
            upstreamAllowanceID: "fixture",
            dataHandlingPolicy: "Synthetic loopback fixture",
            storeResponses: false,
            ownerGroupID: ownerGroupID,
            secretProjectNumber: 1,
            secretID: "hosted-fixture-\(ownerGroupID.uuidString.lowercased())",
            teamSecretIDs: nil,
            platformTeamIDs: nil,
            platformSecretProjectNumber: supportsAssignment ? 1 : nil,
            platformSecretID: supportsAssignment ? "hosted-fixture-platform" : nil,
            teamAWSSecret: nil,
            platformAWSSecret: nil,
            inputBytes: min(wireBytes, 16_384),
            outputBytes: 32_768,
            inputTokens: 4096,
            outputTokens: 4096,
            wireBytes: wireBytes,
            timeoutSeconds: 15
        )
    }

    static func hostedRuntime(
        _ vault: Vault,
        app: Application,
        route: InferenceServingConfiguration.Route,
        policy: OutboundTransportConfiguration,
        operatorSQL: (any SQLDatabase)? = nil,
        reopening: Bool = false,
        beforeCredentialRead: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> InferenceConnectionHTTPRuntime {
        policy.configure(app)
        let client = try HostedAuthoringTransport.makeClient(application: app)
        let key = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(data: Data(repeating: 0x74, count: 32))])
        let resource = try #require(route.secretID)
        let ownerGroupID = try #require(route.ownerGroupID)
        let projectNumber = try #require(route.secretProjectNumber)
        let versionName = "projects/\(projectNumber)/secrets/\(resource)/versions/1"
        let transport: ManagedInferenceCredentialStore.PrepareTransport = { method, _, body in
            switch method {
            case .get:
                return .read {
                    .init(response: {
                        try await beforeCredentialRead()
                        return try await vault.perform(method, body, versionName: versionName)
                    }, cancel: {})
                }
            case .post:
                return .write {
                    .init(response: { try await vault.perform(method, body, versionName: versionName) }, cancel: {})
                }
            }
        }
        let registration = try route.registration(encryption: key, transport: transport, hostedClient: client)
        if !reopening {
            let sql = try #require(operatorSQL ?? (app.db as? any SQLDatabase))
            try await sql.raw("""
                INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                VALUES (\(bind: UUID()), \(bind: route.id), \(bind: route.generation), \(bind: route.revision),
                    \(bind: registration.evidenceSHA256), \(bind: route.upstreamAllowanceID))
                """)
                .run()
            try await sql.raw("""
                INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output)
                VALUES (\(bind: route.upstreamAllowanceID), 10000, 10000)
                """)
                .run()
        }
        let service = InferenceConnectionService(
            database: app.db, authorization: .init(grantorAuthority: authority), routes: [Data(route.id.utf8): registration]
        )
        return .init(service: service, authentication: key)
    }

    static func approveConnection(group: UUID, evidence: String, app: Application, token: String?) async throws -> String {
        let path = "\(apiBasePath)/groups/\(group.uuidString)/inference-connections"
        let create = try await app.sendRequest(.POST, path, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                routeId: routeID, label: "Hosted fixture", credential: "fixture-credential", requestedPurpose: .questionnaireAuthoring
            ))
        })
        try #require(create.status == .created)
        let receipt = try JSONDecoder().decode(Components.Schemas.InferenceCredentialWriteReceipt.self, from: Data(buffer: create.body))
        let connectionID = receipt.value1.connectionId
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
        let approval = try await app.sendRequest(.POST, "\(path)/\(connectionID)/policy-approvals", beforeRequest: { request in
            request.bearerAuth(token)
            try request.encodeJSONBody([
                "routeGeneration": "1", "routeRevision": routeRevision, "evidenceSHA256": evidence,
                "validUntil": expires, "allowedPrincipals": [["issuer": TestApp.researcherIssuer, "subject": "researcher-test-user"]]
            ])
        })
        try #require(approval.status == .created)
        return connectionID
    }

    static func candidateJob(
        _ fixture: Fixture, study: Study, app: Application, token: String?
    ) async throws -> String {
        let base = "\(apiBasePath)/studies/\(try study.requireId())/authoring-jobs"
        let input = Components.Schemas.AuthoringSourceInput(
            requestId: UUID().uuidString, format: fixture.document.format, sourceBase64: fixture.document.bytes.base64EncodedString()
        )
        let created = try await app.sendRequest(.POST, base, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(study.draftRevision)\"")
            try request.encodeJSONBody(input)
        })
        try #require(created.status == .ok)
        let job = try decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: created.body))
        let url = "\(base)/\(job.id)"
        let extracted = try await app.sendRequest(.POST, "\(url)/extraction", beforeRequest: { $0.bearerAuth(token) })
        try #require(extracted.status == .ok)
        return job.id
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    @Test(arguments: [
        (Components.Schemas.AuthoringFormat.docx, false, TerminalCounters.complete),
        (.pdf, false, .complete),
        (.docx, true, .complete),
        (.pdf, false, .missingInput),
        (.pdf, false, .nullInput),
        (.pdf, false, .missingOutput),
        (.pdf, false, .missingUsage),
        (.pdf, false, .nullUsage),
        (.pdf, false, .missingUsageAfterOverrun),
        (.pdf, false, .missingTerminalEvent)
    ])
    func hostedReviewRequiresCurrentSelectionAndTerminalUsage(
        format: Components.Schemas.AuthoringFormat, changeSelection: Bool, terminalCounters: TerminalCounters
    ) async throws {
        let document = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.\(format.rawValue)"))
        let proposal = try String(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.json"), encoding: .utf8)
        let fixture = Fixture(document: .init(bytes: document, format: format), proposal: proposal, terminalCounters: terminalCounters)
        let extractor = AuthoringExtractor { _, _ in .synthetic(try AuthoringJobTests.passages()) }
        let ownerGroupID = UUID()
        let selection = changeSelection ? SelectionFixture() : nil
        defer { selection?.reset() }
        try await HostedAuthoringLoopback.withProvider(configure: { Self.configureProvider($0, fixture: fixture) }) { _, providerURL, policy in
            let route = Self.route(endpoint: providerURL, ownerGroupID: ownerGroupID, supportsAssignment: true)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority,
                authoringExtractor: extractor,
                inferenceConnections: { app in
                    let runtime = try await Self.hostedRuntime(fixture.vault, app: app, route: route, policy: policy) {
                        let hook = selection?.readHook.withLock { $0 }
                        try await hook?()
                    }
                    selection?.service.withLock { $0 = runtime.service }
                    return runtime
                }
            ) { app, token in
                try await Self.exerciseHostedReview(fixture, route: route, selection: selection, app: app, token: token)
            }
        }
    }
}


extension HostedAuthoringFlowTests {
    private final class SelectionFixture: Sendable {
        let service = Mutex<InferenceConnectionService?>(nil)
        let readHook = Mutex<(@Sendable () async throws -> Void)?>(nil)
        let epoch = Mutex<UUID?>(nil)

        func arm(route: InferenceServingConfiguration.Route, connection: String, on database: any Database) async throws {
            let id = try #require(UUID(uuidString: connection))
            let group = try #require(route.ownerGroupID)
            let service = try #require(self.service.withLock { $0 })
            let shared = try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: route.id, digest: route.evidenceSHA256(), group: group, database: database
            )
            readHook.withLock { hook in
                hook = {
                    let restored = try await AuthContext.$current.withValue(HostedAuthoringFlowTests.checkActor()) {
                        try await InferenceConnectionSelectionTests.roundTrip(service, group: group, connection: id, shared: shared)
                    }
                    self.epoch.withLock { $0 = restored }
                }
            }
        }

        func reset() {
            readHook.withLock { $0 = nil }
            service.withLock { $0 = nil }
        }
    }

    static func configureProvider(_ provider: Application, fixture: Fixture, expectedCredential: String = "fixture-credential") {
        provider.middleware.use(CountProviderRequests(vault: fixture.vault))
        provider.post("v1", "responses") { request -> Response in
            #expect(request.headers.bearerAuthorization?.token == expectedCredential)
            #expect(request.headers.first(name: "Accept-Encoding") == "identity")
            try checkReceivedRequest(request, document: fixture.document)
            let proposal = try String(decoding: JSONEncoder().encode(fixture.proposal), as: UTF8.self)
            let events = fixture.terminalCounters.events(proposal: proposal)
            return Response(headers: ["Content-Type": "text/event-stream"], body: .init(string: events))
        }
    }

    static func hostedTarget(
        _ fixture: Fixture, route: InferenceServingConfiguration.Route, app: Application, token: String?
    ) async throws -> HostedJobTarget {
        let ownerGroupID = try #require(route.ownerGroupID)
        let evidence = try route.evidenceSHA256()
        let group = try await GroupFixtures.createGroup(on: app.db, id: ownerGroupID)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        let component = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: study.requireId()).requireId()
        let connection = try await Self.approveConnection(group: study.$group.id, evidence: evidence, app: app, token: token)
        let jobID = try await Self.candidateJob(fixture, study: study, app: app, token: token)
        return HostedJobTarget(
            studyID: try study.requireId(),
            jobID: jobID,
            revision: study.draftRevision,
            componentID: component,
            connectionID: connection
        )
    }

    private static func exerciseHostedReview(
        _ fixture: Fixture, route: InferenceServingConfiguration.Route, selection: SelectionFixture?, app: Application, token: String?
    ) async throws {
        let target = try await hostedTarget(fixture, route: route, app: app, token: token)
        if fixture.document.format == .docx && selection == nil {
            try await Self.verifyJobAuthorization(fixture.document, target: target, on: app, owner: try #require(token))
            #expect(await fixture.vault.reads == 0)
            #expect(await fixture.vault.sends == 0)
        }
        let request = target.hostedRequest()
        try await selection?.arm(route: route, connection: target.connectionID, on: app.db)
        let generated = try await request.send(on: app, token: token)
        #expect(await fixture.vault.reads == 1)
        if let selection {
            try #require(selection.epoch.withLock { $0 } != nil)
            #expect(await fixture.vault.sends == 0)
            #expect(generated.status != .ok)
            let sql = try #require(app.db as? any SQLDatabase)
            let attempt = try #require(try await sql.raw("SELECT outcome FROM hosted_authoring_attempts").first())
            #expect(try attempt.decode(column: "outcome", as: String.self) == "not_sent")
            return
        }
        #expect(await fixture.vault.sends == 1)
        if fixture.terminalCounters != .complete {
            #expect(generated.status == .serviceUnavailable)
            try await Self.verifyMissingTerminalUsage(fixture.terminalCounters, target: target, database: app.db)
            // An attempt without a known outcome refuses another request for its job even when it is no longer charged.
            try await LedgerFixtures.backdate("hosted_authoring_attempts", by: 2 * 86_400, on: app.db)
            let now = Int(Date().timeIntervalSince1970)
            #expect(try await LedgerFixtures.chargedInput(route.upstreamAllowanceID, day: now - now % 86_400, on: app.db) == 0)
            let second = try await target.hostedRequest().send(on: app, token: token)
            #expect(second.status == .serviceUnavailable)
            #expect(await fixture.vault.sends == 1)
            // The same single attempt remains, open or with its observed overrun.
            try await Self.verifyMissingTerminalUsage(fixture.terminalCounters, target: target, database: app.db)
            return
        }
        try #require(generated.status == .ok)
        #expect(generated.headers.first(name: "Cache-Control") == "no-store")
        let result = try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: generated.body))
        #expect(result.candidate?.proposal.componentId == target.componentID.uuidString)
        _ = try await request.send(on: app, token: token)
        #expect(await fixture.vault.sends == 1)
        try await Self.verifyLedger(
            job: #require(UUID(uuidString: result.id)), revision: target.revision, evidence: route.evidenceSHA256(), database: app.db
        )
    }
}


extension HostedAuthoringFlowTests {
    private static func configureCheckProvider(
        _ provider: Application, vault: Vault, afterReceive: @escaping @Sendable () async -> Void = {}
    ) {
        provider.middleware.use(CountProviderRequests(vault: vault))
        provider.post("v1", "responses") { request in
            #expect(request.headers.bearerAuthorization?.token == "fixture-credential")
            try HostedAuthoringWireRequest.validateCheckStorage(Data(buffer: #require(request.body.data)))
            await afterReceive()
            return HostedAuthoringLoopback.checkResponse(reportsUsage: false)
        }
    }

    private static func verifyCheckLedger(
        revision: UUID, route: InferenceServingConfiguration.Route, notSent: Bool, database: any Database
    ) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT credential_id, evidence_sha256, upstream_allowance_id, reserved_input, reserved_output,
                settled_at, result, measured_input, measured_output
            FROM inference_connection_check_attempts
            """)
            .all()
        try #require(rows.count == 1)
        let row = rows[0]
        #expect(try row.decode(column: "credential_id", as: UUID.self) == revision)
        #expect(try row.decode(column: "evidence_sha256", as: String.self) == route.evidenceSHA256())
        #expect(try row.decode(column: "upstream_allowance_id", as: String.self) == route.upstreamAllowanceID)
        #expect(try row.decode(column: "reserved_input", as: Int64.self) == 128)
        #expect(try row.decode(column: "reserved_output", as: Int64.self) == 8)
        #expect((try row.decode(column: "settled_at", as: Int64?.self) != nil) == notSent)
        #expect(try row.decode(column: "result", as: String?.self) == (notSent ? "not_sent" : nil))
        #expect(try row.decode(column: "measured_input", as: Int64?.self) == (notSent ? 0 : nil))
        #expect(try row.decode(column: "measured_output", as: Int64?.self) == (notSent ? 0 : nil))

        let capacity = InferenceLedgerSchema.hasCapacity(
            allowance: "\(bind: route.upstreamAllowanceID)", day: "0", input: "10000", output: "10000"
        )
        let pool = try #require(try await sql.raw("SELECT \(capacity) AS available").first())
        #expect(try pool.decode(column: "available", as: Bool.self) == notSent)
    }

    static func checkActor() -> AuthContext {
        AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "researcher-test-user",
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            isTeamMember: true,
            tokenExpiresAt: .distantFuture
        )
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func cancelledCheckLedgerDistinguishesCommittedNonSendFromProviderReceipt(beforeForwarding: Bool) async throws {
        let vault = Vault()
        let barrier = InferenceCheckCancellationBarrier()
        try await HostedAuthoringLoopback.withProvider(configure: { provider in
            Self.configureCheckProvider(provider, vault: vault) {
                if !beforeForwarding { await barrier.pause() }
            }
        }) { _, endpoint, policy in
            try await TestApp.withApp { app, _ in
                let group = try await GroupFixtures.createGroup(on: app.db, name: "Test Group").requireId()
                let route = Self.route(endpoint: endpoint, ownerGroupID: group)
                let runtime = try await Self.hostedRuntime(vault, app: app, route: route, policy: policy) {
                    if beforeForwarding { await barrier.pause() }
                }
                let service = runtime.service
                try await AuthContext.$current.withValue(Self.checkActor()) {
                    let id = try await service.create(groupID: group, routeID: route.id, label: "Check")
                    let revision = try await service.rotate(groupID: group, connectionID: id, credential: Data("fixture-credential".utf8))
                    let sends = beforeForwarding ? 0 : 1
                    try await barrier.cancelCheck {
                        try await service.check(groupID: group, connectionID: id)
                    } inspect: {
                        try #require(await vault.sends == sends)
                        try await Self.verifyCheckLedger(revision: revision, route: route, notSent: false, database: app.db)
                    }
                    if !beforeForwarding {
                        await #expect(throws: InferenceConnectionService.Failure.checkRateLimited) {
                            _ = try await service.check(groupID: group, connectionID: id)
                        }
                    }
                    #expect(await vault.sends == sends)
                    try await Self.verifyCheckLedger(revision: revision, route: route, notSent: beforeForwarding, database: app.db)
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func checkLedgerReleasesAllowanceOnlyForConfirmedNonSend(refuseAtWireLimit: Bool) async throws {
        let vault = Vault()
        try await HostedAuthoringLoopback.withProvider(configure: { Self.configureCheckProvider($0, vault: vault) }) { _, endpoint, policy in
            try await TestApp.withApp { app, _ in
                let group = try await GroupFixtures.createGroup(on: app.db, name: "Test Group").requireId()
                let route = Self.route(endpoint: endpoint, ownerGroupID: group, wireBytes: refuseAtWireLimit ? 1 : 65_536)
                let runtime = try await Self.hostedRuntime(vault, app: app, route: route, policy: policy)
                let revision = try await AuthContext.$current.withValue(Self.checkActor()) {
                    let id = try await runtime.service.create(groupID: group, routeID: route.id, label: "Check")
                    let revision = try await runtime.service.rotate(groupID: group, connectionID: id, credential: Data("fixture-credential".utf8))
                    #expect(try await runtime.service.check(groupID: group, connectionID: id) == .failed)
                    return revision
                }
                #expect(await vault.reads == 1)
                #expect(await vault.sends == (refuseAtWireLimit ? 0 : 1))
                try await Self.verifyCheckLedger(revision: revision, route: route, notSent: refuseAtWireLimit, database: app.db)
            }
        }
    }
}
