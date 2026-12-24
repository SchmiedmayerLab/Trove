// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import Vapor


extension InferenceServingConfigurationTests {
    private static let awsFields = """
        {"partition":"aws","region":"us-west-2","accountID":"123456789012","secretNamespace":"site-platform"}
        """
    private static let irsa = [
        "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove-server-fixture",
        "AWS_WEB_IDENTITY_TOKEN_FILE": "/synthetic/projected-token"
    ]

    private static func awsRoute(_ fields: String, extraMembers: String = "") -> String {
        route.replacingOccurrences(
            of: #""timeoutSeconds":15"#,
            with: #""timeoutSeconds":15,"platformAWSSecret":\#(fields)\#(extraMembers)"#
        )
    }

    static func platformOnlyAWSRoute(teams: String = "[\"\(ownerGroupID.lowercased())\"]") -> String {
        let teamFields = #""ownerGroupID":"\#(ownerGroupID)","secretProjectNumber":1,"secretID":"synthetic-\#(ownerGroupID.lowercased())","#
        return awsRoute(awsFields).replacingOccurrences(of: teamFields, with: #""platformTeamIDs":\#(teams),"#)
    }

    @Test
    func platformOnlyRouteBindsExactTeamListInEvidence() throws {
        let first = Self.ownerGroupID.lowercased()
        let second = Self.otherGroupID.lowercased()
        let initial = try #require(Self.decode(Self.platformOnlyAWSRoute()).routes.first)
        let digest = try initial.evidenceSHA256()
        #expect(try initial.credentialResources().isEmpty)
        #expect(try Self.decode("\n" + Self.platformOnlyAWSRoute()).routes.first?.evidenceSHA256() == digest)
        let additions = [#"["\#(second)"]"#, #"["\#(first)","\#(second)"]"#, #"["\#(second)","\#(first)"]"#]
        let changedDigests = try additions.map { teams in
            try #require(Self.decode(Self.platformOnlyAWSRoute(teams: teams)).routes.first).evidenceSHA256()
        }
        #expect(Set(changedDigests + [digest]).count == 4)
    }

    @Test
    func rejectsInvalidPlatformTeamBindings() {
        let group = Self.ownerGroupID.lowercased()
        for teams in [
            "null", "[]", "{}", "[null]", #"[""]"#, #"["invalid"]"#,
            #"["\#(Self.ownerGroupID)"]"#, #"["\#(group)","\#(group)"]"#,
            #"["\#(group)","\#(Self.ownerGroupID)"]"#
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try Self.decode(Self.platformOnlyAWSRoute(teams: teams))
            }
        }
        let valid = Self.platformOnlyAWSRoute()
        let awsMember = #","platformAWSSecret":\#(Self.awsFields)"#
        for member in [
            #""ownerGroupID":null"#, #""secretProjectNumber":null"#, #""secretID":null"#, #""teamSecretIDs":null"#,
            #""ownerGroupID":"\#(group)"#, #""secretProjectNumber":1"#, #""secretID":"synthetic-\#(group)"#,
            #""teamSecretIDs":{}"#, #""teamSecretIDs":{"\#(group)":"synthetic-\#(group)"}"#, #""platformTeamIDs":["\#(group)"]"#,
            #""PlatformTeamIDs":["\#(group)"]"#
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try Self.decode(valid.replacingOccurrences(of: awsMember, with: awsMember + "," + member))
            }
        }
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(valid.replacingOccurrences(of: awsMember, with: ""))
        }
    }

    @Test
    func awsTargetFieldsBindRouteEvidence() throws {
        let original = Self.awsFields
        let legacyGoogle = try #require(Self.platformFixtureConfiguration().routes.first)
        let initial = try #require(Self.decode(Self.awsRoute(original)).routes.first)
        let digest = try initial.evidenceSHA256()
        #expect(try legacyGoogle.evidenceSHA256() == "6440b803566681a69b2be118065dc56ac983bb98682016648a495497d6272984")
        #expect(digest == "051ed627a189507198697096bbb1f27c610568082cebb42bc218ee16f3c566fd")
        for fields in [
            original.replacingOccurrences(of: "123456789012", with: "123456789013"),
            original.replacingOccurrences(of: "site-platform", with: "other-platform"),
            original.replacingOccurrences(of: "us-west-2", with: "us-east-1"),
            original.replacingOccurrences(of: #""aws""#, with: #""aws-cn""#).replacingOccurrences(of: "us-west-2", with: "cn-north-1"),
            original.replacingOccurrences(of: #""aws""#, with: #""aws-us-gov""#).replacingOccurrences(of: "us-west-2", with: "us-gov-west-1")
        ] {
            let alternate = try #require(Self.decode(Self.awsRoute(fields)).routes.first)
            #expect(try alternate.evidenceSHA256() != digest)
        }
    }

    @Test(arguments: [#","platformSecretProjectNumber":null"#, #","platformSecretID":null"#])
    func rejectsAWSWithNullGooglePlatformMember(_ member: String) {
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(Self.awsRoute(Self.awsFields, extraMembers: member))
        }
    }

    @Test
    func rejectsGoogleWithNullAWSPlatformMember() {
        let google = #","platformSecretProjectNumber":2,"platformSecretID":"shared-platform""#
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(Self.awsRoute("null", extraMembers: google))
        }
    }

    @Test(arguments: [("aws-cn", "cn-north-1"), ("aws-us-gov", "us-gov-west-1")])
    func usesCanonicalARNPartitionsForWorkloadRolesAndSecrets(_ partition: String, _ region: String) throws {
        let environment = [
            "AWS_ROLE_ARN": "arn:\(partition):iam::123456789012:role/fixture",
            "AWS_WEB_IDENTITY_TOKEN_FILE": "/synthetic/projected-token"
        ]
        let name = "site-platform"
        let vault = try ManagedCredentialVault.AWSSecret(region: region, name: name, environment: environment)
        #expect(vault.ownsARN("arn:\(partition):secretsmanager:\(region):123456789012:secret:\(name)-abc123"))
        let sdkSpelling = partition.replacingOccurrences(of: "-", with: "")
        #expect(!vault.ownsARN("arn:\(sdkSpelling):secretsmanager:\(region):123456789012:secret:\(name)-abc123"))
        let invalid = environment.merging(["AWS_ROLE_ARN": "arn:\(sdkSpelling):iam::123456789012:role/fixture"]) { _, new in new }
        #expect(throws: ManagedCredentialVault.Failure.invalidConfiguration) {
            try ManagedCredentialVault.AWSSecret(region: region, name: name, environment: invalid)
        }
    }

    @Test
    func rejectsIncompleteAmbiguousAndInvalidAWSVaultTargets() {
        for fields in [
            #"{"region":"us-west-2","accountID":"123456789012","secretNamespace":"site-platform"}"#,
            #"{"partition":"aws","accountID":"123456789012","secretNamespace":"site-platform"}"#,
            #"{"partition":"aws","region":"us-west-2","secretNamespace":"site-platform"}"#,
            #"{"partition":"aws","region":"us-west-2","accountID":"123456789012"}"#,
            Self.awsFields.replacingOccurrences(of: #""aws""#, with: #""aws-cn""#),
            Self.awsFields.replacingOccurrences(of: "us-west-2", with: "us-invalid-9"),
            Self.awsFields.replacingOccurrences(of: #""123456789012""#, with: "123456789012"),
            Self.awsFields.replacingOccurrences(of: "123456789012", with: "12345678901x"),
            Self.awsFields.replacingOccurrences(of: "site-platform", with: "-platform"),
            Self.awsFields.replacingOccurrences(of: "site-platform", with: "site"),
            Self.awsFields.replacingOccurrences(of: "site-platform", with: "nested/site-platform"),
            Self.awsFields.replacingOccurrences(of: "site-platform", with: String(repeating: "a", count: 52) + "-platform"),
            Self.awsFields.replacingOccurrences(of: "}", with: #","endpoint":"https://unexpected.example"}"#),
            Self.awsFields.replacingOccurrences(of: "}", with: #","partition":"aws"}"#)
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) { try Self.decode(Self.awsRoute(fields)) }
        }
        for google in [
            #","platformSecretProjectNumber":2,"platformSecretID":"shared-platform""#,
            #","platformSecretProjectNumber":2"#,
            #","platformSecretID":"shared-platform""#
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try Self.decode(Self.awsRoute(Self.awsFields, extraMembers: google))
            }
        }
    }

    @Test
    func awsRouteFactoryScopesPlatformCredentialsAndKeepsTeamOwnership() async throws {
        let configuration = try Self.decode(Self.awsRoute(Self.awsFields))
        let route = try #require(configuration.routes.first)
        let app = try await TestApp.makeApplication()
        do {
            let client = try HostedAuthoringTransport.makeClient(application: app)
            let transport: ManagedInferenceCredentialStore.PrepareTransport = { _, _, _ in
                Issue.record("Creating the AWS vault or a team store must not prepare a Google request")
                throw ManagedInferenceCredentialStore.Failure.unavailable
            }
            for settings in [
                [:],
                Self.irsa.merging(["AWS_ROLE_ARN": "arn:aws:iam::123456789013:role/fixture"]) { _, new in new },
                Self.irsa.merging(["AWS_ROLE_ARN": "arn:aws-cn:iam::123456789012:role/fixture"]) { _, new in new },
                Self.irsa.merging(["AWS_WEB_IDENTITY_TOKEN_FILE": "relative-token"]) { _, new in new },
                Self.irsa.merging(["AWS_ENDPOINT_URL_STS": "https://unexpected.example"]) { _, new in new },
                Self.irsa.merging(["AWS_ENDPOINT_URL_SECRETS_MANAGER": "https://unexpected.example"]) { _, new in new }
            ] {
                #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                    try route.registration(encryption: configuration.encryption, transport: transport, hostedClient: client, environment: settings)
                }
            }
            let registration = try route.registration(
                encryption: configuration.encryption, transport: transport, hostedClient: client, environment: Self.irsa
            )
            let factory = try #require(registration.platformCredentialVault)
            let owner = try #require(UUID(uuidString: Self.ownerGroupID))
            let otherGroup = try #require(UUID(uuidString: Self.otherGroupID))
            let first = try #require(UUID(uuidString: "F0130000-0000-4000-8000-000000000001"))
            let second = try #require(UUID(uuidString: "F0130000-0000-4000-8000-000000000002"))
            let firstVault = try factory(first)
            let secondVault = try factory(second)
            #expect(firstVault.resource.name == "aws-secrets-manager/us-west-2/site-platform-f0130000-0000-4000-8000-000000000001")
            #expect(secondVault.resource.name == "aws-secrets-manager/us-west-2/site-platform-f0130000-0000-4000-8000-000000000002")
            #expect(try factory(first).resource.name == firstVault.resource.name)
            #expect(try registration.evidenceSHA256 == route.evidenceSHA256())
            let firstReference = ManagedCredentialVault.Reference(resource: firstVault.resource.name, version: first.uuidString.lowercased())
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) {
                try await secondVault.access(firstReference, authenticatedData: { _ in Data() }) { _ in
                    Issue.record("The wrong credential's resource reached authorization")
                }
            }
            _ = try await registration.credentialStore(owner, first)
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await registration.credentialStore(otherGroup, first)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}


extension InferenceServingConfigurationTests {
    static func teamOwnedAWSRoute(shared: Bool = false) -> String {
        let team = awsFields.replacingOccurrences(of: "site-platform", with: "site-team")
        let base = shared ? platformOnlyAWSRoute() : route.replacingOccurrences(
            of: #""secretProjectNumber":1,"secretID":"synthetic-\#(ownerGroupID.lowercased())","#, with: ""
        )
        return base.replacingOccurrences(of: #""timeoutSeconds":15"#, with: #""timeoutSeconds":15,"teamAWSSecret":\#(team)"#)
    }

    @Test
    func teamAWSRouteScopesSharedAndOwnedVaults() async throws {
        let group = try #require(UUID(uuidString: Self.ownerGroupID))
        let otherGroup = try #require(UUID(uuidString: Self.otherGroupID))
        let app = try await TestApp.makeApplication()
        do {
            let client = try HostedAuthoringTransport.makeClient(application: app)
            for shared in [false, true] {
                let config = try Self.decode(Self.teamOwnedAWSRoute(shared: shared))
                let route = try #require(config.routes.first)
                let registration = try route.registration(encryption: config.encryption, transport: nil, hostedClient: client, environment: Self.irsa)
                #expect(registration.ownerGroupID == (shared ? nil : group))
                #expect(registration.platformTeams == (shared ? [group] : []))
                #expect((registration.platformCredentialVault != nil) == shared)
                _ = try await registration.credentialStore(group, UUID())
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await registration.credentialStore(otherGroup, UUID())
                }
                #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                    try route.registration(encryption: config.encryption, transport: nil, hostedClient: client, environment: [:])
                }
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test
    func teamAWSRouteRejectsAmbiguousCustodyAndBindsTarget() throws {
        let source = Self.teamOwnedAWSRoute()
        let registration = try #require(Self.decode(source).routes.first)
        let alternate = source.replacingOccurrences(of: "site-team", with: "alternate-team")
        #expect(try Self.decode(alternate).routes.first?.evidenceSHA256() != registration.evidenceSHA256())
        let team = Self.awsFields.replacingOccurrences(of: "site-platform", with: "site-team")
        for invalid in [
            source.replacingOccurrences(of: "site-team", with: "site-platform"),
            source.replacingOccurrences(of: "site-team", with: String(repeating: "a", count: 18) + "-team"),
            source.replacingOccurrences(of: #""ownerGroupID":"\#(Self.ownerGroupID)","#, with: ""),
            source.replacingOccurrences(of: team, with: "null"),
            Self.route.replacingOccurrences(of: #""timeoutSeconds":15"#, with: #""timeoutSeconds":15,"teamAWSSecret":\#(team)"#)
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) { try Self.decode(invalid) }
        }
    }
}


extension InferenceServingConfigurationTests {
    @Test
    func awsNamespacesAreDisjointWithinOneAccountAndRegion() throws {
        let team = Self.teamOwnedAWSRoute()
        let platform = Self.platformOnlyAWSRoute().replacingOccurrences(of: #""id":"synthetic""#, with: #""id":"other""#)
        let nested = platform.replacingOccurrences(of: "site-platform", with: "site-team-platform")
        let nestedTeam = team.replacingOccurrences(of: "site-team", with: "site-platform-team")
        let otherTeam = team.replacingOccurrences(of: #""id":"synthetic""#, with: #""id":"other""#)
        for (first, second) in [(team, nested), (nestedTeam, platform), (team, otherTeam)] {
            for entries in [[first, second], [second, first]] {
                #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                    try Self.decode(entries.joined(separator: ","))
                }
            }
        }
        for disjoint in [
            nested.replacingOccurrences(of: "123456789012", with: "123456789013"),
            nested.replacingOccurrences(of: "us-west-2", with: "us-east-1"),
            nested.replacingOccurrences(of: "site-team-platform", with: "site-teamx-platform")
        ] {
            #expect(try Self.decode(team + "," + disjoint).routes.count == 2)
        }
    }
}
