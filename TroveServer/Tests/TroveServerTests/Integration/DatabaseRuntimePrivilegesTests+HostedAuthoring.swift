// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension DatabaseRuntimePrivilegesTests {
    /// Authoring jobs capture a request-bound principal, which names the verified token's client. The account is a team
    /// member, as the request middleware records for its token.
    private static var hostedActor: AuthContext {
        AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "researcher-test-user",
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            isTeamMember: true,
            executingClientID: KeycloakClientPolicy.defaultDashboardClientID,
            tokenExpiresAt: .distantFuture
        )
    }

    private static func extractedJob(group: UUID, in app: Application) async throws -> StudyService.HostedAuthoringTarget {
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group)
        let studyID = try study.requireId()
        let component = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyID).requireId()
        let studies = app.grove[StudyService.self]
        let job = try await studies.createAuthoringJob(
            studyID: studyID,
            revision: study.draftRevision,
            input: .init(requestId: UUID().uuidString, format: .docx, sourceBase64: Data("Synthetic question".utf8).base64EncodedString())
        )
        let id = try #require(UUID(uuidString: job.id))
        _ = try await studies.extractAuthoringJob(studyID: studyID, id: id)
        return .init(studyID: studyID, jobID: id, requestID: UUID(), baseRevision: study.draftRevision, componentID: component)
    }

    private static func verifyHostedReservation(
        assigned: Bool, group: UUID, runtime: InferenceConnectionHTTPRuntime, route: InferenceServingConfiguration.Route, fixture: RuntimeFixture
    ) async throws {
        let connections = runtime.service
        let app = fixture.runtimeApp
        let connection = try await connections.create(groupID: group, routeID: route.id, label: "Hosted fixture")
        let teamVersion = try await connections.rotate(groupID: group, connectionID: connection, credential: Data("fixture-credential".utf8))
        _ = try await connections.approvePolicy(groupID: group, connectionID: connection, request: .init(
            routeGeneration: route.generation,
            routeRevision: route.revision,
            evidenceSHA256: route.evidenceSHA256(),
            validUntil: Date().addingTimeInterval(300),
            allowedActors: [HostedAuthoringFlowTests.checkActor().auditContext.actor]
        ))
        var shared: IntegrationCredentialRepositoryTests.Fixture?
        var epoch: UUID?
        if assigned {
            let credential = try await InferenceConnectionSelectionTests.sharedCredential(
                routeID: route.id, digest: route.evidenceSHA256(), group: group, database: fixture.operatorDatabase
            )
            epoch = try await InferenceConnectionCheckDispatchTests.selectAssignedCheckCredential(
                credential, group: group, connection: connection, service: connections
            )
            shared = credential
        }
        let studies = app.grove[StudyService.self]
        let target = try await Self.extractedJob(group: group, in: app)
        let measurement = try await studies.measureHostedAuthoringInput(target)
        let claim = try await studies.claimHostedAuthoringInput(measurement, connectionID: connection, connections: connections)
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("""
            SELECT credential_id, platform_assignment_id, platform_version_id, credential_selection_audit_id
            FROM hosted_authoring_attempts WHERE audit_id = \(bind: claim.reservation.auditID)
            """)
            .first())
        #expect(try row.decode(column: "credential_id", as: UUID?.self) == (assigned ? nil : teamVersion))
        #expect(try row.decode(column: "platform_assignment_id", as: UUID?.self) == shared?.assignment)
        #expect(try row.decode(column: "platform_version_id", as: UUID?.self) == shared?.version)
        #expect(try row.decode(column: "credential_selection_audit_id", as: UUID?.self) == epoch)
    }

    @Test(arguments: [false, true])
    func runtimeReservesHostedAuthoringWithSelectedCredential(assigned: Bool) async throws {
        try await Self.withRuntime { fixture in
            let app = fixture.runtimeApp
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let endpoint = try #require(URL(string: "https://127.0.0.1/v1"))
            let route = HostedAuthoringFlowTests.route(endpoint: endpoint, ownerGroupID: group, supportsAssignment: true)
            let runtime = try await HostedAuthoringFlowTests.hostedRuntime(
                .init(), app: app, route: route, policy: .init(environment: .development), operatorSQL: fixture.admin
            )
            try await configureServices(
                for: app,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: QuestionnaireWorkerReply.validator(),
                sourceKeyring: TestApp.sourceKeyring(),
                grantorAuthority: HostedAuthoringFlowTests.authority,
                authoringExtractor: .init { _, _ in .synthetic(try AuthoringJobTests.passages()) }
            )
            try await AuthContext.$current.withValue(Self.hostedActor) {
                try await Self.verifyHostedReservation(assigned: assigned, group: group, runtime: runtime, route: route, fixture: fixture)
            }
        }
    }
}
