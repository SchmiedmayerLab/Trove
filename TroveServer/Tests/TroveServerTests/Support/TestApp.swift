//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import JWTKit
import Logging
import NIOPosix
import OpenAPIRuntime
@testable import TroveServer
import Vapor
import VaporTesting


enum TestApp {
    enum Token: Sendable {
        /// No token — unauthenticated request.
        case none
        /// Researcher token; the group paths state the test researcher's memberships and study grants (see `TeamFixtures`).
        case researcher(groups: [String] = ["/Test Group/admin"])
        /// Participant token with the given subject (identity provider ID).
        case participant(subject: String, email: String = "test@example.com")
    }

    // Synthetic fixtures only. At least 64 bytes also supports the HS512 rejection test.
    static let testSecret = String(repeating: "primary-test-key-", count: 4)
    static let rotatedTestSecret = String(repeating: "rotated-test-key-", count: 4)
    static let wrongTestSecret = String(repeating: "invalid-test-key-", count: 4)
    /// The two realms of a deployment: researchers sign in to one, participants to the other.
    static let researcherIssuer = "https://identity.example.test/realms/trove-researchers"
    static let participantIssuer = "https://identity.example.test/realms/trove"
    static let apiAudience = "trove-api"
    static let participantRole = "trove-participant"
    /// The definition namespace of test publications.
    @TaskLocal static var studyCanonicalBase: String? = "https://studies.trove.test/fhir"

    static func sourceKeyring() throws -> SourceIdentityKeyring {
        try .init(currentKeyID: "synthetic-fixture", keys: ["synthetic-fixture": SymmetricKey(data: Data(repeating: 0x71, count: 32))])
    }

    /// Isolated inline-record service tests need no configured application after reopening their database.
    static func clinicalService(database: any Database, validator: FHIRValidationClient) -> ClinicalEventService {
        let transfers = RecordingTransferService(
            database: database, storage: ObjectStorageService(provider: InMemoryObjectStorageProvider()), limits: .standard
        )
        return ClinicalEventService(database: database, validator: validator, recordings: transfers)
    }

    static func withApp( // swiftlint:disable:this function_body_length
        token tokenConfig: Token = .researcher(),
        storageProvider: any ObjectStorageProvider = InMemoryObjectStorageProvider(),
        validator: FHIRValidationClient? = nil,
        grantorAuthority: GrantorAuthorityProvider = .unavailable,
        platformAdministration: PlatformAdministrationStandIn? = nil,
        teamInvitations: TeamInvitationSettings? = nil,
        directory: DirectoryService? = nil,
        authoringExtractor: AuthoringExtractor? = nil,
        recordingDownloadByteLimit: String? = nil,
        collectionCapacity: CollectionCapacityConfiguration = .standard,
        taskAssignmentSettings: TaskAssignmentSettings? = nil,
        browserDownloads: StudyExportBrowserDownloads.Configuration = .init(),
        clientPolicy: KeycloakClientPolicy = .production,
        logger: Logger? = nil,
        repeatableReadDefault: Bool = false,
        postgresConnectionsPerEventLoop: Int = 2,
        providerRuntime: (@Sendable (Application, AuthorizationService, StudyRepository) -> ProviderRuntime)? = nil,
        scheduleRefresh: @escaping RefreshNotificationService.Schedule = RefreshNotificationService.inBackground,
        refreshNotifications: (any RefreshNotificationTransport)? = nil,
        inferenceConnections: (@Sendable (Application) async throws -> InferenceConnectionHTTPRuntime)? = nil,
        sourceRevision: SourceRevision? = nil,
        membershipRecovery: (@Sendable (Application) throws -> RecoveryMembershipMode)? = nil,
        _ test: @escaping @Sendable (Application, String?) async throws -> Void
    ) async throws {
        let app = try await makeApplication()
        app.logger = logger ?? app.logger

        do {
            let keys = try await configureTesting(
                app,
                storageProvider: storageProvider,
                validator: validator,
                grantorAuthority: grantorAuthority,
                platformAdministration: platformAdministration,
                teamInvitations: teamInvitations,
                directory: directory,
                authoringExtractor: authoringExtractor,
                recordingDownloadByteLimit: recordingDownloadByteLimit,
                collectionCapacity: collectionCapacity,
                taskAssignmentSettings: taskAssignmentSettings,
                browserDownloads: browserDownloads,
                clientPolicy: clientPolicy,
                repeatableReadDefault: repeatableReadDefault,
                postgresConnectionsPerEventLoop: postgresConnectionsPerEventLoop,
                providerRuntime: providerRuntime,
                scheduleRefresh: scheduleRefresh,
                refreshNotifications: refreshNotifications,
                inferenceConnections: inferenceConnections,
                sourceRevision: sourceRevision,
                membershipRecovery: membershipRecovery
            )
            let tokens = TeamFixtures.registered(for: keys) ?? TeamFixtures.TokenPaths(database: app.db)
            let token: String? = try await TeamFixtures.$tokens.withValue(tokens) {
                switch tokenConfig {
                case .none:
                    nil
                case .researcher(let groups):
                    try await signToken(keys: keys, subject: TeamFixtures.researcherSubject, roles: [], groups: groups)
                case let .participant(subject, email):
                    try await signToken(
                        keys: keys, realm: .participant, subject: subject, email: email, roles: [participantRole], clientID: "trove-app"
                    )
                }
            }
            try await TeamFixtures.$tokens.withValue(tokens) {
                try await test(app, token)
            }
        } catch {
            do {
                try await TestDatabase.shutdown(app)
            } catch {
                app.logger.error("Isolated test database cleanup failed; disposable test databases may remain")
            }
            throw error
        }
        // Each invocation owns its complete database. Dispose it rather than
        // deleting domain rows through production relationships or audit guards.
        try await TestDatabase.shutdown(app)
    }

    /// Each application uses one existing loop so database pools do not grow with host CPU count.
    /// The shared NIO group owns the loop; application shutdown must not stop it.
    static func makeApplication() async throws -> Application {
        let app = try await Application.make(.testing, .shared(MultiThreadedEventLoopGroup.singleton.next()))
        try OutboundTransportConfiguration(environment: .development).configure(app)
        return app
    }

    static func withS3Storage(
        configuration: S3ObjectStorageConfiguration,
        test: @Sendable (S3ObjectStorageProvider) async throws -> Void
    ) async throws {
        let app = try await makeApplication()
        var provider: S3ObjectStorageProvider?
        do {
            let storage = try S3ObjectStorageProvider(application: app, config: configuration)
            provider = storage
            try await test(storage)
            try await storage.shutdown()
            provider = nil
            try await app.asyncShutdown()
        } catch {
            try? await provider?.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }

    static func configureTesting(
        _ app: Application,
        storageProvider: any ObjectStorageProvider = InMemoryObjectStorageProvider(),
        validator: FHIRValidationClient? = nil,
        grantorAuthority: GrantorAuthorityProvider = .unavailable,
        platformAdministration: PlatformAdministrationStandIn? = nil,
        teamInvitations: TeamInvitationSettings? = nil,
        directory: DirectoryService? = nil,
        authoringExtractor: AuthoringExtractor? = nil,
        recordingDownloadByteLimit: String? = nil,
        collectionCapacity: CollectionCapacityConfiguration = .standard,
        taskAssignmentSettings: TaskAssignmentSettings? = nil,
        browserDownloads: StudyExportBrowserDownloads.Configuration = .init(),
        clientPolicy: KeycloakClientPolicy = .production,
        repeatableReadDefault: Bool = false,
        postgresConnectionsPerEventLoop: Int = 2,
        providerRuntime: (@Sendable (Application, AuthorizationService, StudyRepository) -> ProviderRuntime)? = nil,
        scheduleRefresh: @escaping RefreshNotificationService.Schedule = RefreshNotificationService.inBackground,
        refreshNotifications: (any RefreshNotificationTransport)? = nil,
        inferenceConnections: (@Sendable (Application) async throws -> InferenceConnectionHTTPRuntime)? = nil,
        sourceRevision: SourceRevision? = nil,
        membershipRecovery: (@Sendable (Application) throws -> RecoveryMembershipMode)? = nil
    ) async throws -> JWTKeyCollection {
        try await TestDatabase.configure(
            for: app, repeatableReadDefault: repeatableReadDefault, postgresConnectionsPerEventLoop: postgresConnectionsPerEventLoop
        )
        configureMigrations(for: app)
        try await app.autoMigrate()
        let runtime: (@Sendable (AuthorizationService, StudyRepository) -> ProviderRuntime)? = providerRuntime.map { make in
            { @Sendable authorization, studies in make(app, authorization, studies) }
        }
        try await configureServices(
            for: app,
            storageProvider: storageProvider,
            validator: validator ?? FHIRValidationClient(application: app),
            sourceKeyring: TestApp.sourceKeyring(),
            grantorAuthority: grantorAuthority,
            platformAdministration: platformAdministration,
            // Tests never read the invitation settings from the environment or a local `.env` file.
            teamInvitations: teamInvitations ?? TeamInvitationSettings(),
            // Tests never read the directory values from the environment either.
            directory: directory ?? DirectoryService(),
            recordingDownloadByteLimit: recordingDownloadByteLimit,
            collectionCapacity: collectionCapacity,
            studyCanonicalBase: studyCanonicalBase,
            authoringExtractor: authoringExtractor,
            taskAssignmentSettings: taskAssignmentSettings,
            providerRuntime: runtime,
            refreshNotifications: refreshNotifications,
            scheduleRefresh: scheduleRefresh,
            membershipRecovery: try membershipRecovery?(app) ?? .inactive
        )

        let inferenceRuntime = try await inferenceConnections?(app)
        try await inferenceRuntime?.service.validateRouteRegistrations()
        return try await configureTransport(
            for: app,
            browserDownloads: browserDownloads,
            clientPolicy: clientPolicy,
            inferenceConnections: inferenceRuntime,
            sourceRevision: sourceRevision,
            identityClaim: app.grove[TeamInvitationSettings.self].identityClaim
        )
    }

    static func configureTransport(
        for app: Application,
        browserDownloads: StudyExportBrowserDownloads.Configuration = .init(),
        clientPolicy: KeycloakClientPolicy = .production,
        inferenceConnections: InferenceConnectionHTTPRuntime? = nil,
        sourceRevision: SourceRevision? = nil,
        identityClaim: String? = nil
    ) async throws -> JWTKeyCollection {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: testSecret), digestAlgorithm: .sha256, kid: "test-key")
        await keys.add(hmac: HMACKey(from: rotatedTestSecret), digestAlgorithm: .sha256, kid: "rotated-test-key")

        let middlewares: [any ServerMiddleware] = [
            ErrorMiddleware(logger: app.logger),
            AuthMiddleware(
                // The synthetic keys sign tokens of both realms; RealmSeparationTests uses distinct keys.
                researcherKeys: FixedTokenKeys(collection: keys, identifiers: ["test-key", "rotated-test-key"]),
                participantKeys: FixedTokenKeys(collection: keys, identifiers: ["test-key", "rotated-test-key"]),
                tokenPolicy: try tokenPolicy(algorithm: "HS256"),
                participantRole: participantRole,
                isTeamMember: { [database = app.db] actor in try await TeamAuthority.isMember(actor, on: database) },
                logger: app.logger,
                auditConfiguration: try .init(applicationRevision: "test-revision"),
                clientPolicy: clientPolicy,
                identityClaim: identityClaim
            )
        ]

        try configureRoutes(
            for: app,
            middlewares: middlewares,
            browserDownloads: browserDownloads,
            inferenceConnections: inferenceConnections,
            sourceRevision: sourceRevision
        )
        if browserDownloads.identity != nil {
            try configureRoutes(
                for: app,
                middlewares: middlewares,
                browserDownloads: browserDownloads,
                inferenceConnections: inferenceConnections,
                routePrefix: "replica-b"
            )
        }

        TeamFixtures.register(TeamFixtures.TokenPaths(database: app.db), for: keys)
        return keys
    }

    static func tokenPolicy(algorithm: String = "RS256") throws -> KeycloakTokenPolicy {
        try KeycloakTokenPolicy(
            researcherIssuer: researcherIssuer, participantIssuer: participantIssuer, apiAudience: apiAudience, algorithm: algorithm
        )
    }
}


extension TestApp {
    /// Claims of a researcher token about the person.
    struct TokenPerson: Sendable {
        var claims: [String: String] = [:]
        var emailVerified = false
        var name: String?
    }

    static func signToken(
        keys: JWTKeyCollection,
        realm: KeycloakRealm = .researcher,
        subject: String = "test-user",
        email: String = "test@example.com", // swiftlint:disable:this function_default_parameter_at_end
        roles: [String],
        groups: [String] = [],
        expiration: Date = Date().addingTimeInterval(3600),
        clientID: String? = "trove-web",
        sessionID: String? = UUID().uuidString,
        person: TokenPerson = .init()
    ) async throws -> String {
        // The token carries no groups; the test application stores the subject's memberships and grants instead.
        if realm == .researcher, !groups.isEmpty, let tokens = TeamFixtures.tokens ?? TeamFixtures.registered(for: keys) {
            try await tokens.assign(groups, to: .init(issuer: researcherIssuer, subject: subject))
        }
        let payload = KeycloakJWTPayload(
            iss: .init(value: realm == .researcher ? researcherIssuer : participantIssuer),
            aud: .init(value: [apiAudience]),
            sub: .init(value: subject),
            exp: .init(value: expiration),
            nbf: nil,
            email: email,
            roles: roles,
            azp: clientID,
            sid: sessionID,
            emailVerified: person.emailVerified,
            name: person.name,
            stringClaims: person.claims
        )
        return try await keys.sign(payload, kid: "test-key")
    }
}
