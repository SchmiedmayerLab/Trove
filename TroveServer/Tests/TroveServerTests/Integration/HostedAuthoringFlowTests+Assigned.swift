// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension HostedAuthoringFlowTests {
    enum AssignedOutcome: CaseIterable, Sendable {
        case accepted, revokedBeforeRead, revokedBeforeSend
    }

    private final class AssignedFixture: Sendable {
        let group: UUID
        let shared: IntegrationCredentialRepositoryTests.Fixture
        let outcome: AssignedOutcome
        let reads = Mutex<Int>(0)
        let service = Mutex<InferenceConnectionService?>(nil)

        init(group: UUID, shared: IntegrationCredentialRepositoryTests.Fixture, outcome: AssignedOutcome) {
            self.group = group
            self.shared = shared
            self.outcome = outcome
        }

        func runtime(_ base: InferenceConnectionHTTPRuntime) throws -> InferenceConnectionHTTPRuntime {
            let database = base.service.database
            let registered = try #require(base.service.configuredRoute(HostedAuthoringFlowTests.routeID))
            let revoke: @Sendable () async throws -> Void = { [self] in
                try await InferenceConnectionCheckDispatchTests.revokeAssignedGrant(shared, group: group, on: database)
                // A new grant of the same version cannot authorize work admitted on the revoked assignment.
                try await database.transaction { [self] transaction in
                    try await IntegrationCredentialRepository.assignPlatformCredential(
                        shared.grant(group: group, id: UUID()),
                        target: shared.target,
                        on: transaction,
                        refreshAuthority: { IntegrationCredentialRepositoryTests.platformActor }
                    )
                }
            }
            let vault = try InferenceConnectionCheckDispatchTests.checkVault(
                shared: shared,
                beforeRead: { [self] in if outcome == .revokedBeforeRead { try await revoke() } },
                startRead: { [self] in reads.withLock { $0 += 1 } }
            )
            let hosted = try #require(registered.hostedAuthoring)
            let route = InferenceConnectionService.Route(
                generation: registered.generation,
                revision: registered.revision,
                evidenceSHA256: registered.evidenceSHA256,
                ownerGroupID: group,
                hostedAuthoring: .init(
                    endpoint: hosted.endpoint,
                    model: hosted.model,
                    budget: hosted.budget,
                    maximumWireBytes: hosted.maximumWireBytes,
                    timeout: hosted.timeout
                ) { [self] bytes, limit, gate in
                    if outcome == .revokedBeforeSend { try await revoke() }
                    return try await hosted.makeSession(bytes, limit, gate)
                },
                platformCredentialVault: vault,
                credentialStore: registered.teamCredentialStore
            )
            let connections = InferenceConnectionService(
                database: database, authorization: base.service.authorization, routes: [Data(HostedAuthoringFlowTests.routeID.utf8): route]
            )
            service.withLock { $0 = connections }
            return .init(service: connections, authentication: base.authentication)
        }

        func verifyAttempt(target: HostedJobTarget, epoch: UUID, on database: any Database) async throws {
            let sql = try #require(database as? any SQLDatabase)
            let rows = try await sql.raw("""
                SELECT h.credential_id, h.platform_assignment_id, h.platform_version_id, h.credential_selection_audit_id, h.outcome,
                    a.inference_dispatch, a.study_id, a.group_id, a.target_id
                FROM hosted_authoring_attempts h JOIN audit_events a ON a.id = h.audit_id
                WHERE a.action = 'authoring.job.disclosure' AND a.scope_kind = 'study' AND a.outcome = 'disclosure_intent'
                """)
                .all()
            try #require(rows.count == 1)
            let row = rows[0]
            #expect(try row.decode(column: "study_id", as: UUID.self) == target.studyID)
            #expect(try row.decode(column: "group_id", as: UUID.self) == group)
            #expect(try row.decode(column: "target_id", as: UUID.self) == UUID(uuidString: target.jobID))
            #expect(try row.decode(column: "credential_id", as: UUID?.self) == nil)
            #expect(try row.decode(column: "platform_assignment_id", as: UUID.self) == shared.assignment)
            #expect(try row.decode(column: "platform_version_id", as: UUID.self) == shared.version)
            #expect(try row.decode(column: "credential_selection_audit_id", as: UUID.self) == epoch)
            #expect(try row.decode(column: "outcome", as: String.self) == (outcome == .accepted ? "measured" : "not_sent"))
            let audit = try row.decode(column: "inference_dispatch", as: String.self)
            let fields = audit.split(separator: "/", omittingEmptySubsequences: false)
            try #require(fields.count == 15)
            #expect(fields[8] == shared.version.uuidString.lowercased())
            #expect(audit.hasSuffix("/" + epoch.uuidString.lowercased() + "/assigned/" + shared.assignment.uuidString.lowercased()))
            #expect(!audit.contains(shared.resource) && !audit.contains("active-check-fixture"))
        }
    }

    private static func exerciseAssigned(
        _ fixture: Fixture, assigned: AssignedFixture, evidence: String, app: Application, token: String?
    ) async throws {
        let group = try await GroupFixtures.createGroup(on: app.db, id: assigned.group)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        let part = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: study.requireId()).requireId()
        let connection = try await Self.approveConnection(group: assigned.group, evidence: evidence, app: app, token: token)
        let job = try await Self.candidateJob(fixture, study: study, app: app, token: token)
        let target = try HostedJobTarget(
            studyID: study.requireId(), jobID: job, revision: study.draftRevision, componentID: part, connectionID: connection
        )
        let service = try #require(assigned.service.withLock { $0 })
        try await app.db.transaction { try await IntegrationCredentialRepositoryTests.seed(assigned.shared, group: assigned.group, on: $0) }
        let epoch = try await AuthContext.$current.withValue(Self.checkActor()) {
            try await InferenceConnectionCheckDispatchTests.selectAssignedCheckCredential(
                assigned.shared, group: assigned.group, connection: #require(UUID(uuidString: connection)), service: service
            )
        }
        let response = try await target.hostedRequest().send(on: app, token: token)
        if assigned.outcome == .accepted {
            try #require(response.status == .ok)
            let result = try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: response.body))
            #expect(result.candidate?.proposal.componentId == part.uuidString)
        } else {
            #expect(response.status != .ok)
            let retry = try await target.hostedRequest().send(on: app, token: token)
            #expect(retry.status != .ok)
        }
        #expect(await fixture.vault.reads == 0)
        #expect(await fixture.vault.sends == (assigned.outcome == .accepted ? 1 : 0))
        #expect(assigned.reads.withLock { $0 } == (assigned.outcome == .revokedBeforeRead ? 0 : 1))
        try await assigned.verifyAttempt(target: target, epoch: epoch, on: app.db)
    }

    @Test(arguments: AssignedOutcome.allCases)
    func hostedJobUsesOnlyItsAdmittedAssignment(outcome: AssignedOutcome) async throws {
        let document = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.docx"))
        let proposal = try String(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.json"), encoding: .utf8)
        let fixture = Fixture(document: .init(bytes: document, format: .docx), proposal: proposal)
        let group = UUID()
        try await HostedAuthoringLoopback.withProvider(configure: {
            Self.configureProvider($0, fixture: fixture, expectedCredential: "active-check-fixture")
        }) { _, endpoint, policy in
            let route = Self.route(endpoint: endpoint, ownerGroupID: group, supportsAssignment: true)
            let reviewed = try InferenceConnectionService.ReviewedCredentialRoute(
                id: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256()
            )
            let assigned = try AssignedFixture(group: group, shared: .init(target: reviewed.target()), outcome: outcome)
            defer { assigned.service.withLock { $0 = nil } }
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: Self.authority(teamID: group),
                authoringExtractor: .init { _, _ in .synthetic(try AuthoringJobTests.passages()) },
                inferenceConnections: { app in
                    try await assigned.runtime(Self.hostedRuntime(fixture.vault, app: app, route: route, policy: policy))
                }
            ) { app, token in
                try await Self.exerciseAssigned(fixture, assigned: assigned, evidence: reviewed.evidenceSHA256, app: app, token: token)
            }
        }
    }
}
