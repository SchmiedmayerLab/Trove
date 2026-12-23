//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer
import VaporTesting


struct PublicationAuthorityTests {
    enum Authority: CaseIterable, Sendable {
        case allowed, editor, investigator, disabled, membershipRemoved, adminRemoved, dataExporter, wrongSubject, unavailable
    }

    @Test(arguments: Authority.allCases)
    func publicationRequiresCurrentEditAuthority(authority: Authority) async throws {
        let app = try await TestApp.makeApplication()
        do {
            let provider = authority == .unavailable ? GrantorAuthorityProvider.unavailable : .init { actor in
                .init(
                    issuer: actor.issuer,
                    subject: authority == .wrongSubject ? "other-researcher" : actor.subject,
                    enabled: authority != .disabled
                )
            }
            _ = try await TestApp.configureTesting(app, grantorAuthority: provider)
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            // Publication needs the administrator role or an editing grant that Trove stores for the publishing researcher.
            let groups: [String] = switch authority {
            case .membershipRemoved: []
            case .adminRemoved: ["/Test Group/researcher"]
            case .editor: ["/Test Group/researcher", "/Test Group/study-editor"]
            case .investigator: ["/Test Group/researcher", "/Test Group/principal-investigator"]
            case .dataExporter: ["/Test Group/researcher", "/Test Group/data-exporter"]
            default: ["/Test Group/admin"]
            }
            try await TeamFixtures.grant(groups, on: app.db, to: "publishing-researcher")
            if [.allowed, .editor, .investigator].contains(authority) {
                try await authorizePublication(app: app, studyID: study.requireId())
            } else {
                await #expect {
                    try await authorizePublication(app: app, studyID: study.requireId())
                } throws: { error in
                    (error as? ServerError)?.status == (authority == .unavailable ? .serviceUnavailable : .forbidden)
                }
            }
            try await TestDatabase.shutdown(app)
        } catch {
            try? await TestDatabase.shutdown(app)
            throw error
        }
    }

    @Test(arguments: [DelegationPreset.inspectStudy, .editStudyDraft])
    func delegationPresetsNeverGrantPublication(preset: DelegationPreset) {
        #expect(!preset.permissions.contains(.publish))
    }

    private func authorizePublication(app: Application, studyID: UUID) async throws {
        let context = AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "publishing-researcher",
            email: "researcher@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-cli"
        )
        try await AuthContext.$current.withValue(context) {
            let authorization = app.grove[AuthorizationService.self]
            let access = try await authorization.delegation.prepare(.apply, operation: .publish)
            try await app.db.transaction { transaction in
                let study = try await app.grove[StudyRepository.self].lockStudy(id: studyID, on: transaction)
                _ = try await authorization.delegation.recheck(access, stage: .apply, study: study, on: transaction)
            }
        }
    }
}
