//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Logging


/// People for the invitation form: those who signed in before and, when the deployment has a directory, those the
/// directory finds. The directory only suggests and checks identities; invitations are created and accepted as without it.
extension GroupService {
    /// The state of the directory in an answer; nil when the deployment has none.
    enum DirectoryState: Sendable {
        case available
        case unavailable
        /// The caller used their directory allowance; the directory was not asked.
        case limited
    }

    struct Candidates: Sendable {
        let people: [ResearcherIdentityRepository.Person]
        let directory: DirectoryState?
    }

    static let candidateLimit = 10

    /// Logs the kind of failure without the query, the people or the directory's diagnostic message.
    private static func logDirectoryFailure(_ error: any Error) {
        let kind = switch error {
        case LDAPMessage.Failure.result(let code): "result code \(code)"
        case is LDAPMessage.Failure: "protocol error"
        case is LDAPConnection.Failure: "session ended"
        default: String(describing: type(of: error))
        }
        Logger(label: "trove.directory").warning("Directory request failed: \(kind)")
    }

    /// Up to ten people who match the query: people who signed in before first, then people from the directory that
    /// the team could invite. A directory that fails leaves the people who signed in before, with `unavailable`.
    func invitationCandidates(groupID: UUID, query input: String) async throws -> Candidates {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        let query = input.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r")).lowercased()
        guard query.utf8.allSatisfy({ $0 < 0x80 }), (2...100).contains(query.utf8.count) else {
            throw ServerError.badRequest("Search with 2 to 100 ASCII characters")
        }
        let directory = directoryService.directory
        let (known, admitted) = try await groupEffect(groupID) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(
                access, on: transaction, lock: false, isolationEstablished: true
            )
            let admitted = directory == nil
                ? false
                : try await DirectoryService.admit(administration.actor, kind: "search", in: groupID, on: transaction)
            let known = try await ResearcherIdentityRepository.candidates(matching: query, kind: self.invitationSettings.kind, on: transaction)
            return (known, admitted)
        }
        guard let directory else {
            return Candidates(people: known, directory: nil)
        }
        guard admitted else {
            return Candidates(people: known, directory: .limited)
        }
        let found: [DirectoryPerson]
        do {
            found = try await directory.search(query, limit: Self.candidateLimit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logDirectoryFailure(error)
            try await recheckDirectoryScope(access)
            return Candidates(people: known, directory: .unavailable)
        }
        var people = known
        for person in found where people.count < Self.candidateLimit && isInvitable(person.identity)
            && !people.contains(where: { $0.identity == person.identity }) {
            people.append(.init(displayName: person.displayName, identity: person.identity, email: person.email))
        }
        try await recheckDirectoryScope(access)
        return Candidates(people: people, directory: .available)
    }

    /// Whether the directory knows the identity, and the allowed fields it returned for it. Requires a directory.
    func lookUpInvitationIdentity(groupID: UUID, identity input: String) async throws -> (identity: String, person: DirectoryPerson?) {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        guard let directory = directoryService.directory else { throw DirectoryService.Failure.notConfigured }
        guard let identity = TeamInvitationSettings.normalized(input, kind: invitationSettings.kind) else {
            throw ServerError.badRequest(invitationSettings.kind == .email ? "Check an email address in ASCII" : "Check an account name in ASCII")
        }
        guard isInvitable(identity) else {
            throw ServerError.badRequest("The domain of the identity is not allowed")
        }
        let admitted = try await groupEffect(groupID) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(
                access, on: transaction, lock: false, isolationEstablished: true
            )
            return try await DirectoryService.admit(administration.actor, kind: "lookup", in: groupID, on: transaction)
        }
        guard admitted else {
            throw DirectoryService.Failure.rateLimited
        }
        let person: DirectoryPerson?
        do {
            person = try await directory.lookUp(identity)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logDirectoryFailure(error)
            throw DirectoryService.Failure.unavailable
        }
        try await recheckDirectoryScope(access)
        return (identity, person)
    }

    /// External directory work holds no SQL locks; recheck the scope before returning its data.
    private func recheckDirectoryScope(_ access: TeamAdministrationAccess) async throws {
        if case .active = recovery {
            try await groupEffect(access.groupID) { transaction in
                _ = try await self.authorizationService.authorizeTeamAdministration(
                    access, on: transaction, lock: false, isolationEstablished: true
                )
            }
        }
    }

    /// Whether an invitation could name the identity under the deployment's domain rule, without the database: a value
    /// with `@` needs an allowed domain.
    private func isInvitable(_ identity: String) -> Bool {
        guard let domain = TeamInvitationSettings.domain(of: identity) else {
            return true
        }
        return invitationSettings.allowedDomains.contains(domain)
    }
}
