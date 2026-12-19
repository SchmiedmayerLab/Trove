//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import FluentPostgresDriver
import Foundation
import GroveFHIRContract
import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    @Test
    func actualRuntimeRetainsInstallationCredentialsAndPermanentRevocation() async throws {
        try await Self.withRuntime { fixture in
            try await ParticipantFixtures.createParticipant(on: fixture.database)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = SourceInstallationService(
                    database: fixture.database,
                    keyring: try .init(currentKeyID: "current", keys: ["current": SymmetricKey(size: .bits256)])
                )
                let credential = try SourceInstallationCredential(
                    base64: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
                )
                let id = UUID()
                let registered = try await service.register(registrationID: id, repositoryKind: .healthKit, credential: credential)
                let sql = try #require(fixture.database as? any SQLDatabase)
                for statement in [
                    "UPDATE source_installations SET credential_verifier = credential_verifier",
                    "UPDATE source_installations SET source_id = source_id",
                    "DELETE FROM source_installations", "TRUNCATE source_installations CASCADE"
                ] {
                    await #expect {
                        try await sql.raw(SQLQueryString(statement)).run()
                    } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
                }
                #expect(try await service.recover(registrationID: id, credential: credential).registration == registered)
                let (revoked, changed) = try await service.revoke(registrationID: id)
                #expect(changed)
                #expect(revoked.installation.revokedAt != nil)
                await #expect {
                    try await sql.raw("UPDATE source_installations SET revoked_at = NULL").run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
                #expect(try await service.find(registrationID: id) == revoked)
                await #expect { try await service.recover(registrationID: id, credential: credential) } throws: {
                    ($0 as? ServerError)?.status.code == 409
                }
                try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            }
        }
    }

    @Test
    func actualRuntimeCanProvisionAndRecoverIdentity() async throws {
        try await Self.withRuntime { fixture in
            let identity = try await Self.registerIdentity(on: fixture.database)
            let store = SourceIdentityKeyStore(keyring: try .init(currentKeyID: "current", keys: ["current": SymmetricKey(size: .bits256)]))
            let created = try await fixture.database.transaction { try await store.provision(context: identity, on: $0) }
            let recovered = try await fixture.database.transaction {
                try await store.recover(sourceID: identity.sourceID, participantID: identity.participantID, on: $0)
            }
            #expect(created.key == recovered.key)
            let sql = try #require(fixture.database as? any SQLDatabase)
            for table in CreateSourceIdentityKeys.tables {
                for operation in ["UPDATE \(table) SET source_id = source_id", "DELETE FROM \(table)", "TRUNCATE \(table) CASCADE"] {
                    await #expect {
                        try await sql.raw(SQLQueryString(operation)).run()
                    } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
                }
            }
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }
}


extension DatabaseRuntimePrivilegesTests {
    private static func registerIdentity(on database: any Database) async throws -> SourceIdentityKeyContext {
        _ = try await ParticipantFixtures.createParticipant(on: database)
        let context = AuthContext(
            issuer: TestApp.participantIssuer,
            subject: "test-participant",
            email: "participant@example.test",
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
        let binding = try await AuthContext.$current.withValue(context) {
            try await SourceBindingFixture.unprovisioned(on: database)
        }
        return try SourceIdentityKeyContext(
            owner: (binding.participantID, binding.id),
            keyID: binding.keyID,
            epoch: KeyEpoch(1),
            identifierRoot: binding.identifierRoot,
            repository: BusinessIdentifier(system: IdentifierSystem(binding.identifierRoot + "/repository"), value: "healthkit")
        )
    }
}
