//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveHealthKit
import GroveLocalization
import JWTKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


private typealias StudyDraftValidation = Components.Schemas.StudyDraftValidation


@Suite(.serialized)
struct AuthIntegrationTests {
    @Test
    func unauthenticatedReturns401() async throws {
        try await withFixtures(token: .none) { app, token, endpoints in
            for endpoint in endpoints {
                try await self.expectStatus(.unauthorized, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func expiredTokenReturns401() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256)

            let expiredToken = try await TestApp.signToken(
                keys: keys,
                roles: [],
                groups: ["/Test Group/admin"],
                expiration: Date().addingTimeInterval(-60)
            )

            try await app.test(.GET, "\(apiBasePath)/groups", beforeRequest: { req in
                req.bearerAuth(expiredToken)
            }) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test
    func wrongSignatureReturns401() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let wrongKeys = JWTKeyCollection()
            await wrongKeys.add(hmac: HMACKey(from: TestApp.wrongTestSecret), digestAlgorithm: .sha256)

            let badToken = try await TestApp.signToken(
                keys: wrongKeys,
                roles: [],
                groups: ["/Test Group/admin"]
            )

            try await app.test(.GET, "\(apiBasePath)/groups", beforeRequest: { req in
                req.bearerAuth(badToken)
            }) { response in
                #expect(response.status == .unauthorized)
            }
        }
    }

    @Test
    func wrongGroupReturns403() async throws {
        try await withFixtures(token: .researcher(groups: ["/Other Group/admin"])) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresGroupAccess {
                try await self.expectStatus(.forbidden, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func researcherDeniedAdminActions() async throws {
        try await withFixtures(token: .researcher(groups: ["/Test Group/researcher"])) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresGroupAccess && endpoint.minRole > .researcher {
                try await self.expectStatus(.forbidden, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func researcherAllowedActions() async throws {
        let endpoints = Self.allEndpoints(.dummy)
        for index in endpoints.indices where endpoints[index].requiresAuthenticationOnly
            || endpoints[index].requiresGroupAccess && endpoints[index].minRole <= .researcher {
            guard !endpoints[index].requiresDataReader, !endpoints[index].requiresExporter, !endpoints[index].requiresTaskExcusal else { continue }
            try await withFixtures(token: .researcher(groups: ["/Test Group/researcher"])) { app, token, endpoints in
                let endpoint = endpoints[index]
                try await self.expectStatus(endpoint.successStatus, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func adminAllowedActions() async throws {
        let endpoints = Self.allEndpoints(.dummy)
        for index in endpoints.indices {
            let endpoint = endpoints[index]
            guard endpoint.requiresGroupAccess, endpoint.minRole == .admin else { continue }
            try await withFixtures(token: .researcher(), preparePublication: true) { app, token, endpoints in
                let endpoint = endpoints[index]
                try await self.expectStatus(endpoint.successStatus, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func participantDeniedResearcherEndpoints() async throws {
        try await TestApp.withApp(token: .participant(subject: "participant-test-user")) { app, token in
            let endpoints = Self.allEndpoints(.dummy)

            for endpoint in endpoints where !endpoint.isParticipant && !endpoint.requiresAuthenticationOnly {
                try await self.expectStatus(.forbidden, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func researcherDeniedParticipantEndpoints() async throws {
        try await TestApp.withApp { app, token in
            let endpoints = Self.allEndpoints(.dummy)

            for endpoint in endpoints where endpoint.isParticipant {
                try await self.expectStatus(.forbidden, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func participantAllowedActions() async throws {
        try await withFixtures(token: .participant(subject: "participant-test-user")) { app, token, endpoints in
            for endpoint in endpoints where endpoint.isParticipant || endpoint.requiresAuthenticationOnly {
                try await self.expectStatus(endpoint.successStatus, for: endpoint, token: token, on: app)
            }
        }
    }

    @Test
    func allAPIEndpointsCoveredByAuthTests() async throws {
        try await TestApp.withApp { app, _ in
            let registeredRoutes = Self.normalizedRoutes(from: app)
            let testedRoutes = Self.normalizedTestedRoutes()
                .union(StudyExportBrowserDownloadTests.bearerAuthRoutes)
                .union(StudyExportBrowserDownloadTests.formCapabilityRoutes)
                .union(SourceRevisionTests.publicRoutes)

            let missing = registeredRoutes.subtracting(testedRoutes)
            let extra = testedRoutes.subtracting(registeredRoutes)

            #expect(missing.isEmpty, "Routes missing from auth tests: \(missing.sorted())")
            #expect(extra.isEmpty, "Auth tests reference non-existent routes: \(extra.sorted())")
        }
    }

    // MARK: - Instance Helpers

    private func withFixtures(
        token tokenConfig: TestApp.Token,
        preparePublication: Bool = false,
        _ test: @escaping @Sendable (Application, String?, [AuthEndpoint]) async throws -> Void
    ) async throws {
        try await TestApp.withApp(token: tokenConfig, validator: Self.validator, grantorAuthority: Self.authority) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let groupId = try group.requireId()
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: groupId)
            let studyId = try study.requireId()
            let healthData = try await ComponentFixtures.createHealthDataComponent(on: app.db, studyId: studyId)
            let healthDataId = try healthData.requireId()
            let informational = try await ComponentFixtures.createInformationalComponent(on: app.db, studyId: studyId)
            let informationalId = try informational.requireId()
            let questionnaire = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: studyId)
            let questionnaireId = try questionnaire.requireId()
            try await StudyFixtures.approveAdministrationLanguages(studyID: studyId, on: app.db)
            let schedule = try await ComponentFixtures.createSchedule(on: app.db, componentId: questionnaireId)
            let scheduleId = try schedule.requireId()
            let validationID = try await Self.validationID(
                studyId: studyId,
                preparePublication: preparePublication,
                app: app,
                token: token
            )

            if case .participant(let subject, _) = tokenConfig {
                try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject)
            }

            let ids = FixtureIDs(
                groupId: groupId,
                studyId: studyId,
                healthDataId: healthDataId,
                informationalId: informationalId,
                questionnaireId: questionnaireId,
                scheduleId: scheduleId,
                draftRevision: study.draftRevision,
                validationID: validationID
            )
            try await test(app, token, Self.allEndpoints(ids))
        }
    }

    private func expectStatus(
        _ expected: HTTPStatus,
        for endpoint: AuthEndpoint,
        token: String?,
        on app: Application
    ) async throws {
        try await app.test(endpoint.method, endpoint.path, beforeRequest: { req in
            let sourceWrite = endpoint.path.contains("/participant/sources/")
                && (endpoint.path.contains("/events") || endpoint.path.hasSuffix("/record-bundles")
                    || endpoint.path.hasSuffix("/omissions") || endpoint.path.contains("/recording-transfers/")
                    || endpoint.path.hasSuffix("/account-attributes"))
            if sourceWrite || endpoint.path.contains("/collection-reconciliations") {
                req.sourceInstallation(dummyUUID)
            }
            req.bearerAuth(token)
            if let ifMatch = endpoint.ifMatch {
                req.headers.replaceOrAdd(name: "If-Match", value: ifMatch)
            }
            if endpoint.method == .POST,
               endpoint.path.hasSuffix("/completion") || endpoint.path.hasSuffix("/failure") || endpoint.path.hasSuffix("/lifecycle-transitions") {
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            }
            if endpoint.path.contains("/participant/tasks/"), endpoint.path.hasSuffix("/receipt") {
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            }
            if endpoint.method == .POST, endpoint.path.hasSuffix("/consents") {
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
                req.headers.replaceOrAdd(name: "If-Match", value: EnrollmentStateTag.make(enrollmentID: dummyUUID, version: 1))
            }
            if let body = endpoint.body {
                if let contentType = endpoint.contentType {
                    req.headers.contentType = contentType
                }
                req.body = .init(data: body)
            }
        }) { response in
            #expect(response.status == expected, "Expected \(expected.code) for \(endpoint.method.rawValue) \(endpoint.path), got \(response.status.code)")
        }
    }
}


extension AuthIntegrationTests {
    /// A validated candidate when the publication is prepared, otherwise an unknown candidate ID.
    private static func validationID(
        studyId: UUID,
        preparePublication: Bool,
        app: Application,
        token: String?
    ) async throws -> UUID {
        guard preparePublication else {
            return UUID()
        }
        // Keep the retained-study deletion control independent of endpoint execution order.
        try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: studyId)
        let response = try await PublicationWorkflowFixtures.validate(studyId, app: app, token: token)
        try #require(response.status == .created)
        return try #require(UUID(uuidString: response.content.decode(StudyDraftValidation.self).candidate?.id ?? ""))
    }
}


// The cells of the study access table for the routes of each kind.
extension AuthIntegrationTests {
    /// The audit record: `audit-reader`, `principal-investigator` or the administrator role in the study's team.
    @Test(arguments: [
        (["/Test Group/admin"], HTTPStatus.ok),
        (["/Test Group/researcher"], HTTPStatus.forbidden),
        (["/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/audit-reader"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/data-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/data-exporter"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/study-editor"], HTTPStatus.forbidden),
        (["/Test Group/audit-reader", "/Test Group/researcher", "/Test Group/admin"], HTTPStatus.ok)
    ])
    func auditRecordNeedsAnAuditGrantOrTeamAdministration(groups: [String], expected: HTTPStatus) async throws {
        try await withFixtures(token: .researcher(groups: groups)) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresAuditReader {
                try await self.expectStatus(expected, for: endpoint, token: token, on: app)
            }
        }
    }

    /// Data inspection: `data-reader`, `data-exporter` or `principal-investigator`; no team role.
    @Test(arguments: [
        (["/Test Group/admin"], HTTPStatus.forbidden),
        (["/Test Group/researcher"], HTTPStatus.forbidden),
        (["/Test Group/data-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/admin", "/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/study-editor"], HTTPStatus.forbidden),
        (["/Test Group/admin", "/Test Group/data-reader"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/data-reader"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/data-exporter"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], HTTPStatus.ok),
        (["/Test Group/data-reader", "/Test Group/researcher", "/Test Group/admin"], HTTPStatus.ok)
    ])
    func dataInspectionNeedsADataGrant(groups: [String], expected: HTTPStatus) async throws {
        try await withFixtures(token: .researcher(groups: groups)) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresDataReader {
                try await self.expectStatus(expected == .ok ? endpoint.successStatus : expected, for: endpoint, token: token, on: app)
            }
        }
    }

    /// Exports and their downloads: `data-exporter` or `principal-investigator`; no team role.
    @Test(arguments: [
        (["/Test Group/admin"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/data-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/admin", "/Test Group/data-reader", "/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/study-editor"], HTTPStatus.forbidden),
        (["/Test Group/data-exporter"], HTTPStatus.forbidden),
        // Grants without a membership in the team grant nothing.
        (["/Test Group/data-reader", "/Test Group/principal-investigator"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/data-exporter"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], HTTPStatus.ok),
        (["/Test Group/admin", "/Test Group/data-exporter"], HTTPStatus.ok)
    ])
    func exportsNeedTheExporterOrInvestigatorGrant(groups: [String], expected: HTTPStatus) async throws {
        try await withFixtures(token: .researcher(groups: groups)) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresExporter {
                try await self.expectStatus(expected == .ok ? endpoint.successStatus : expected, for: endpoint, token: token, on: app)
            }
        }
    }

    /// Editing, validating and publishing the study definition and managing its invitation codes: `study-editor`,
    /// `principal-investigator` or the administrator role in the study's team, which `adminAllowedActions` covers.
    @Test(arguments: [
        ["/Test Group/researcher", "/Test Group/study-editor"],
        ["/Test Group/researcher", "/Test Group/principal-investigator"]
    ])
    func studyEditingAllowsTheEditorAndInvestigatorGrants(groups: [String]) async throws {
        let endpoints = Self.allEndpoints(.dummy)
        for index in endpoints.indices where endpoints[index].requiresStudyEditing {
            try await withFixtures(token: .researcher(groups: groups), preparePublication: true) { app, token, endpoints in
                let endpoint = endpoints[index]
                try await self.expectStatus(endpoint.successStatus, for: endpoint, token: token, on: app)
            }
        }
    }

    /// Team members without an editing grant read the study definition but do not change it.
    @Test(arguments: [
        ["/Test Group/researcher"],
        ["/Test Group/researcher", "/Test Group/data-reader"],
        ["/Test Group/researcher", "/Test Group/data-exporter"],
        ["/Test Group/researcher", "/Test Group/audit-reader"],
        // Grants without a membership in the team grant nothing.
        ["/Test Group/study-editor"]
    ])
    func studyEditingNeedsAnEditGrantOrTeamAdministration(groups: [String]) async throws {
        try await withFixtures(token: .researcher(groups: groups)) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresStudyEditing {
                try await self.expectStatus(.forbidden, for: endpoint, token: token, on: app)
            }
        }
    }

    /// Task excusal: `study-editor` or `principal-investigator`; no team role and no data grant.
    @Test(arguments: [
        (["/Test Group/admin"], HTTPStatus.forbidden),
        (["/Test Group/researcher"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/data-reader"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/data-exporter"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/audit-reader"], HTTPStatus.forbidden),
        (["/Test Group/admin", "/Test Group/data-exporter"], HTTPStatus.forbidden),
        (["/Test Group/study-editor"], HTTPStatus.forbidden),
        (["/Test Group/researcher", "/Test Group/study-editor"], HTTPStatus.ok),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], HTTPStatus.ok),
        (["/Test Group/admin", "/Test Group/study-editor"], HTTPStatus.ok)
    ])
    func taskExcusalNeedsTheEditorOrInvestigatorGrant(groups: [String], expected: HTTPStatus) async throws {
        try await withFixtures(token: .researcher(groups: groups)) { app, token, endpoints in
            for endpoint in endpoints where endpoint.requiresTaskExcusal {
                try await self.expectStatus(expected == .ok ? endpoint.successStatus : expected, for: endpoint, token: token, on: app)
            }
        }
    }
}
