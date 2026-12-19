//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


/// The invitation form's directory: suggestions and checks for inviters only, audited and rate limited, and no change
/// for a deployment without a directory.
struct DirectoryLookupTests {
    /// A directory with fixed people that counts the requests it receives.
    final class FixedDirectory: PeopleDirectory {
        let people: [DirectoryPerson]
        let fails: Bool
        let requests = Mutex(0)

        init(people: [DirectoryPerson], fails: Bool = false) {
            self.people = people
            self.fails = fails
        }

        func search(_ query: String, limit: Int) async throws -> [DirectoryPerson] {
            requests.withLock { $0 += 1 }
            if fails { throw LDAPConnection.Failure.closed }
            return Array(people.filter { $0.identity.hasPrefix(query) || ($0.displayName?.lowercased().contains(query) ?? false) }.prefix(limit))
        }

        func lookUp(_ identity: String) async throws -> DirectoryPerson? {
            requests.withLock { $0 += 1 }
            if fails { throw LDAPConnection.Failure.closed }
            return people.first { $0.identity == identity }
        }
    }

    static let accounts = try? TeamInvitationSettings(identityClaim: "preferred_username", allowedDomains: ["example.edu"])
    static let directoryPeople = [
        DirectoryPerson(identity: "jdoe", displayName: "Jane Doe", email: "jdoe@example.edu"),
        DirectoryPerson(identity: "jroe", displayName: "Jan Roe", email: nil),
        // An identity outside the allowed domains is never suggested.
        DirectoryPerson(identity: "jo@elsewhere.org", displayName: "Jo Elsewhere", email: nil)
    ]

    static func candidates(_ query: String, in team: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitation-candidates?query=\(query)") { $0.bearerAuth(token) }
    }

    static func check(_ identity: String, in team: UUID, token: String, app: Application) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitation-identity?identity=\(identity)") { $0.bearerAuth(token) }
    }

    static func directoryAudits(on database: any Database) async throws -> [TeamFixtures.AuditRow] {
        try await TeamFixtures.auditRows(on: database).filter { $0.action == "team.directory.searched" }
    }

    @Test
    func withoutADirectoryTheFormBehavesAsBefore() async throws {
        try await TeamFixtures.withApp(teamInvitations: Self.accounts) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let person = ResearcherIdentityRepository.Person(displayName: "Jane Doe", identity: "jdoe", email: nil)
            try await ResearcherIdentityRepository.record(TeamInvitationTests.researcher("jdoe"), as: person, kind: .account, on: app.db)
            let policy = try await app.sendRequest(.GET, "\(apiBasePath)/team-invitations/policy") { $0.bearerAuth(token) }
            #expect(try policy.content.decode(Components.Schemas.TeamInvitationPolicy.self).directory == false)
            let found = try await Self.candidates("jd", in: team, token: token, app: app)
            let body = try found.content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(body.people.map(\.identity) == ["jdoe"] && body.directory == nil)
            #expect(!found.body.string.contains("directory"))
            #expect(try await Self.check("jdoe", in: team, token: token, app: app).status == .notFound)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func invitersFindPeopleInTheDirectory() async throws {
        let directory = FixedDirectory(people: Self.directoryPeople)
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, directory: DirectoryService(directory: directory)) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            // A person who signed in before comes first and is not repeated from the directory.
            let person = ResearcherIdentityRepository.Person(displayName: "Jan Roe", identity: "jroe", email: "jroe@example.edu")
            try await ResearcherIdentityRepository.record(TeamInvitationTests.researcher("jroe"), as: person, kind: .account, on: app.db)
            let policy = try await app.sendRequest(.GET, "\(apiBasePath)/team-invitations/policy") { $0.bearerAuth(token) }
            #expect(try policy.content.decode(Components.Schemas.TeamInvitationPolicy.self).directory)

            let found = try await Self.candidates("j", in: team, token: token, app: app)
            #expect(found.status == .badRequest)
            let response = try await Self.candidates("jo", in: team, token: token, app: app)
            let body = try response.content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(body.directory == .available)
            #expect(body.people.isEmpty)
            let named = try await Self.candidates("jroe", in: team, token: token, app: app)
                .content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(named.people.map(\.identity) == ["jroe"] && named.people.first?.email == "jroe@example.edu")
            let all = try await Self.candidates("ja", in: team, token: token, app: app)
                .content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(all.people.map(\.identity) == ["jroe", "jdoe"])
            #expect(all.people.last?.displayName == "Jane Doe" && all.people.last?.email == "jdoe@example.edu")

            let known = try await Self.check("JDoe", in: team, token: token, app: app).content.decode(Components.Schemas.TeamInvitationIdentity.self)
            #expect(known.identity == "jdoe" && known.known && known.person?.displayName == "Jane Doe")
            // An identity that an invitation could not name is not looked up.
            #expect(try await Self.check("jo@elsewhere.org", in: team, token: token, app: app).status == .badRequest)
            let unknown = try await Self.check("jdeo", in: team, token: token, app: app)
                .content.decode(Components.Schemas.TeamInvitationIdentity.self)
            #expect(unknown.identity == "jdeo" && !unknown.known && unknown.person == nil)

            // Each directory request is audited with the acting identity and the team, without the query.
            let audits = try await Self.directoryAudits(on: app.db)
            #expect(audits.count == 5 && directory.requests.withLock { $0 } == 5)
            #expect(audits.allSatisfy { $0.actor == "administrator" && $0.group == team && $0.target == team })
            #expect(audits.map(\.version) == ["search", "search", "search", "lookup", "lookup"])
        }
    }

    @Test
    func peopleWhoMayNotInviteGetNothingFromTheDirectory() async throws {
        let directory = FixedDirectory(people: Self.directoryPeople)
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, directory: DirectoryService(directory: directory)) { app in
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            try await GroupFixtures.createGroup(on: app.db, name: "Other")
            let tokens = [
                try await TeamFixtures.token("member", groups: ["/Lab/researcher"]),
                try await TeamFixtures.token("other-administrator", groups: ["/Other/admin"]),
                try await TeamFixtures.token("stranger")
            ]
            for token in tokens {
                let search = try await Self.candidates("jdoe", in: team, token: token, app: app)
                #expect(search.status == .forbidden && !search.body.string.contains("Jane"))
                let check = try await Self.check("jdoe", in: team, token: token, app: app)
                #expect(check.status == .forbidden && !check.body.string.contains("Jane"))
            }
            let participant = try await TestApp.signToken(
                keys: TeamFixtures.keys(), realm: .participant, subject: "participant", roles: [TestApp.participantRole], clientID: "trove-app"
            )
            #expect(try await Self.candidates("jdoe", in: team, token: participant, app: app).status == .forbidden)
            #expect(try await app.sendRequest(.GET, "\(apiBasePath)/groups/\(team)/invitation-identity?identity=jdoe").status == .unauthorized)
            #expect(directory.requests.withLock { $0 } == 0)
            #expect(try await TeamFixtures.auditRows(on: app.db).isEmpty)
        }
    }

    @Test
    func searchesAreRateLimitedPerPerson() async throws {
        let directory = FixedDirectory(people: Self.directoryPeople)
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, directory: DirectoryService(directory: directory)) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let deputy = try await TeamFixtures.token("deputy", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let person = ResearcherIdentityRepository.Person(displayName: "Jo Doe", identity: "jdoe-local", email: nil)
            try await ResearcherIdentityRepository.record(TeamInvitationTests.researcher("jdoe-local"), as: person, kind: .account, on: app.db)
            // Searches before the window do not count.
            let sql = try #require(app.db as? any SQLDatabase)
            for _ in 0..<DirectoryService.allowance {
                try await sql.raw("""
                    INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action, scope_kind, group_id, target_id,
                        target_version, outcome, correlation_id)
                    VALUES (\(bind: UUID()), \(bind: Date().addingTimeInterval(-DirectoryService.window - 1)), \(bind: TestApp.researcherIssuer),
                        'administrator', 'team.directory.searched', 'group', \(bind: team), \(bind: team), 'search', 'succeeded', \(bind: UUID()))
                    """)
                    .run()
            }
            for index in 0..<DirectoryService.allowance {
                let response = index.isMultiple(of: 2)
                    ? try await Self.candidates("jd", in: team, token: administrator, app: app)
                    : try await Self.check("jdoe", in: team, token: administrator, app: app)
                #expect(response.status == .ok)
            }
            // Beyond the allowance the form keeps the people who signed in before, and the directory is not asked.
            let limited = try await Self.candidates("jd", in: team, token: administrator, app: app)
                .content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(limited.directory == .limited && limited.people.map(\.identity) == ["jdoe-local"])
            #expect(try await Self.check("jdoe", in: team, token: administrator, app: app).status == .tooManyRequests)
            // The refused requests neither reach the directory nor count; another person keeps their allowance.
            #expect(directory.requests.withLock { $0 } == DirectoryService.allowance)
            #expect(try await Self.candidates("jd", in: team, token: deputy, app: app).status == .ok)
            let audits = try await Self.directoryAudits(on: app.db)
            #expect(audits.filter { $0.actor == "administrator" }.count == 2 * DirectoryService.allowance)
            #expect(audits.filter { $0.actor == "deputy" }.count == 1)
        }
    }

    @Test
    func aFailingDirectoryLeavesThePeopleWhoSignedIn() async throws {
        let directory = FixedDirectory(people: Self.directoryPeople, fails: true)
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, directory: DirectoryService(directory: directory)) { app in
            let token = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let person = ResearcherIdentityRepository.Person(displayName: "Jan Roe", identity: "jroe", email: nil)
            try await ResearcherIdentityRepository.record(TeamInvitationTests.researcher("jroe"), as: person, kind: .account, on: app.db)
            let body = try await Self.candidates("jr", in: team, token: token, app: app)
                .content.decode(Components.Schemas.TeamInvitationCandidates.self)
            #expect(body.people.map(\.identity) == ["jroe"] && body.directory == .unavailable)
            #expect(try await Self.check("jroe", in: team, token: token, app: app).status == .serviceUnavailable)
        }
    }

    @Test
    func aDirectoryPersonIsInvitedAndAcceptsAtTheFirstSignIn() async throws {
        let directory = FixedDirectory(people: Self.directoryPeople)
        try await TeamFixtures.withApp(teamInvitations: Self.accounts, directory: DirectoryService(directory: directory)) { app in
            let administrator = try await TeamFixtures.token("administrator", groups: ["/Lab/admin"])
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Lab").requireId()
            let found = try await Self.candidates("jane", in: team, token: administrator, app: app)
                .content.decode(Components.Schemas.TeamInvitationCandidates.self)
            let identity = try #require(found.people.first?.identity)
            #expect(identity == "jdoe")
            #expect(try await TeamInvitationTests.invite(identity, to: team, token: administrator, app: app).status == .created)
            // The directory stores nothing: the person is recorded only when they sign in.
            #expect(try await ResearcherIdentityRepository.isKnown("jdoe", kind: .account, on: app.db) == false)
            let jdoe = try await TeamFixtures.token("jdoe-subject", email: "jdoe@example.edu", person: .init(claims: ["preferred_username": "jdoe"]))
            let accepted = try await app.sendRequest(.POST, "\(apiBasePath)/team-invitations/accept") { $0.bearerAuth(jdoe) }
            let acceptance = try accepted.content.decode(Components.Schemas.TeamInvitationAcceptance.self)
            #expect(acceptance.accepted.map(\.groupId) == [team.uuidString])
        }
    }
}
