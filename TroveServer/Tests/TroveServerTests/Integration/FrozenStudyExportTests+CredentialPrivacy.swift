// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


extension FrozenStudyExportTests {
    private final class CredentialVaultFixture: Sendable {
        private let saved = Mutex<Data?>(nil)

        func prepare(method: ManagedInferenceCredentialStore.Method, url: URL, body: Data?) throws
            -> ManagedInferenceCredentialStore.PreparedRequest {
            let name = "projects/1/secrets/synthetic/versions/1"
            switch method {
            case .post:
                guard url.path() == "/v1/projects/1/secrets/synthetic:addVersion", let body else {
                    throw ManagedInferenceCredentialStore.Failure.unavailable
                }
                return .write {
                    try self.saved.withLock {
                        guard $0 == nil else { throw ManagedInferenceCredentialStore.Failure.unavailable }
                        $0 = body
                    }
                    let response = Data(#"{"name":"\#(name)","state":"ENABLED"}"#.utf8)
                    return .init(response: { response }, cancel: {})
                }
            case .get:
                guard url.path() == "/v1/" + name + ":access", body == nil else {
                    throw ManagedInferenceCredentialStore.Failure.unavailable
                }
                return .read {
                    guard let saved = self.saved.withLock({ $0 }),
                          var response = try JSONSerialization.jsonObject(with: saved) as? [String: Any] else {
                        throw ManagedInferenceCredentialStore.Failure.unavailable
                    }
                    response["name"] = name
                    let bytes = try JSONSerialization.data(withJSONObject: response)
                    return .init(response: { bytes }, cancel: {})
                }
            }
        }
    }

    private static func seedInferenceCredential(_ marker: String, groupID: UUID, on app: Application) async throws {
        let vault = CredentialVaultFixture()
        let inference = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false, teamPath: "/Test Group")
        let service = try await InferenceConnectionServiceTests.service(
            inference, database: app.db, ownerGroupID: groupID, credentialTransport: .init(prepare: vault.prepare)
        )
        try await TeamFixtures.grant(["/Test Group/admin"], on: app.db, to: "test-researcher")
        let administrator = AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: "test-researcher",
            email: "",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            isTeamMember: true,
            tokenExpiresAt: Date().addingTimeInterval(300)
        )
        try await AuthContext.$current.withValue(administrator) {
            let connection = try await service.create(groupID: groupID, routeID: "registered", label: "Fixture authoring")
            let revision = try await service.rotate(groupID: groupID, connectionID: connection, credential: Data(marker.utf8))
            let metadata = try await service.metadata(groupID: groupID, connectionID: connection)
            try #require(metadata.credentialRevision == revision && metadata.lastFour == String(marker.suffix(4)))
            let route = try #require(service.configuredRoute("registered", for: groupID))
            let selected = try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                let row = try await InferenceConnectionService.lockConnection(groupID: groupID, connectionID: connection, on: sql)
                return try await InferenceConnectionService.activeCredential(
                    row, target: (groupID, connection), route: route, on: transaction, sql: sql
                )
            }
            try #require(selected.teamVersionID == revision)
            let recovered = try await selected.read(route: route, groupID: groupID, connectionID: connection) { submit in
                try await submit()
            }
            let recoveredMatches = recovered == Data(marker.utf8)
            try #require(recoveredMatches)
        }
    }

    @Test
    func frozenArchiveOmitsTheStudyTeamsInferenceCredential() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: Self.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let studyID = fixture.studyIDs[0]
            let study = try #require(try await Study.find(studyID, on: app.db))
            let groupID = study.$group.id
            let marker = UUID().uuidString + "-ZQWy"
            let markerSuffix = String(marker.suffix(4))
            try await Self.seedInferenceCredential(marker, groupID: groupID, on: app)
            _ = try await StudyDataFixture.accept(fixture, on: app)
            let exporter = try #require(bearer)
            let path = try await FrozenTaskExportTests.create(studyID, app: app, bearer: exporter)
            let result = try await FrozenTaskExportTests.execute(path, app: app, bearer: exporter)
            #expect(result.manifest.recordCount == 1 && result.manifest.outputCount == 1)
            let entries = try TarArchiveFixture.extract(result.data).entries
            try #require(!entries.isEmpty)
            let secret = Data(marker.utf8)
            let suffix = Data(markerSuffix.utf8)
            for entry in entries {
                let pathContainsCredential = entry.path.contains(marker) || entry.path.contains(markerSuffix)
                let bytesContainCredential = (entry.bytes.range(of: secret) ?? entry.bytes.range(of: suffix)) != nil
                try #require(!pathContainsCredential && !bytesContainCredential)
            }
            try Self.checkArchive(result.data, manifest: result.manifest)
        }
    }
}
