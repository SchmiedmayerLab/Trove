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


@Suite
struct AuthContextTests {
    private static let participantRole = "trove-participant"

    private func makeContext(
        realm: KeycloakRealm = .researcher,
        roles: [String] = [],
        isTeamMember: Bool = false,
        access: KeycloakClientPolicy.Access = .interactive
    ) -> AuthContext {
        AuthContext(
            issuer: realm == .researcher ? TestApp.researcherIssuer : TestApp.participantIssuer,
            subject: "test",
            email: "test@example.com",
            roles: roles,
            realm: realm,
            participantRole: Self.participantRole,
            isTeamMember: isTeamMember,
            clientAccess: access
        )
    }

    // MARK: - GroupRole Hierarchy

    @Test
    func adminIsGreaterThanResearcher() {
        #expect(AuthContext.GroupRole.admin > .researcher)
        #expect(AuthContext.GroupRole.researcher < .admin)
        #expect(AuthContext.GroupRole.admin == .admin)
    }

    // MARK: - Populations

    @Test
    func checkIsResearcherThrowsWithNoContext() {
        #expect(throws: ServerError.self) { try AuthContext.checkIsResearcher() }
    }

    /// A researcher realm account is a researcher without a membership; its teams decide what it reaches.
    @Test
    func researcherRealmAccountsAreResearchers() throws {
        try AuthContext.$current.withValue(makeContext()) { try AuthContext.checkIsResearcher() }
        #expect(throws: ServerError.self) {
            try AuthContext.$current.withValue(makeContext()) { try AuthContext.checkIsParticipant() }
        }
    }

    @Test
    func participantRealmAccountsAreOnlyParticipants() throws {
        let participant = makeContext(realm: .participant, roles: [Self.participantRole], isTeamMember: true)
        try AuthContext.$current.withValue(participant) { try AuthContext.checkIsParticipant() }
        #expect(!participant.isTeamMember)
        #expect(throws: ServerError.self) {
            try AuthContext.$current.withValue(participant) { try AuthContext.checkIsResearcher() }
        }
        #expect(throws: ServerError.self) {
            try AuthContext.$current.withValue(makeContext(realm: .participant)) { try AuthContext.checkIsParticipant() }
        }
    }

    @Test
    func delegatedClientsAreNotInteractiveResearchers() {
        let delegated = makeContext(isTeamMember: true, access: .delegatedDraft)
        #expect(!delegated.isResearcher)
        #expect(throws: ServerError.self) {
            try AuthContext.$current.withValue(delegated) { try AuthContext.checkIsResearcher() }
        }
    }
}
