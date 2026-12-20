//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Grove
import GroveVapor
import JWTKit
import OpenAPIRuntime
import OpenAPIVapor
import TroveAPIServer
import Vapor


private func usesEphemeralUITestServices(_ app: Application) -> Bool {
    app.environment == .testing && Environment.get("TROVE_UI_TEST_MODE") == "true"
}

private func configureDatabases(for app: Application, ephemeral: Bool) async throws {
    try RecoveryMembershipMode.requireInactiveConfiguration(ProcessInfo.processInfo.environment)
    let taskObservationFinalization = Environment.get("TASK_OBSERVATION_FINALIZATION_ENABLED") ?? "false"
    guard ["true", "false"].contains(taskObservationFinalization) else {
        throw ServerError.conflict("Invalid task observation finalization configuration")
    }
    let finalizationEnabled = taskObservationFinalization == "true"
    if app.environment.isTaskObservationDrain && !finalizationEnabled {
        throw ServerError.conflict("Task observation finalization is disabled")
    }
    if ephemeral {
        guard !finalizationEnabled else { throw AuditError.unsupportedDatabase }
        app.logger.info("Configuring ephemeral UI-test databases...")
        try DatabaseConfiguration.inMemory.configure(for: app)
    } else {
        app.logger.info("Configuring PostgreSQL database connection...")
        try DatabaseConfiguration.postgres.configure(for: app)
        if !app.environment.usesSchemaOwnerLogin {
            try await DatabaseRuntimePrivileges.validate(
                on: app.db,
                mode: app.environment.isArtifactCleanup ? .cleanup : .serving,
                taskObservationFinalization: finalizationEnabled
            )
        }
        try await DatabaseConfiguration.postgres.validatePrerequisites(for: app, runtime: !app.environment.usesSchemaOwnerLogin)
    }
    configureMigrations(for: app, taskObservationFinalization: finalizationEnabled)
    if ephemeral {
        try await app.autoMigrate()
        app.logger.info("Ephemeral UI-test databases configured.")
    } else {
        app.logger.info("PostgreSQL database configured.")
    }
}

func configureDevelopmentCORS(for app: Application, enabled: Bool = Environment.appEnvironment == .development) {
    guard enabled else {
        return
    }
    app.middleware.use(
        CORSMiddleware(configuration: .init(
            allowedOrigin: .any(["http://localhost:3000", "http://localhost:3001"]),
            allowedMethods: [.GET, .POST, .PUT, .PATCH, .DELETE, .OPTIONS],
            allowedHeaders: [
                .accept, .authorization, .contentType, .origin, .xRequestedWith, .ifMatch,
                "Trove-Delegation-ID", "Trove-Source-Installation-ID", "Trove-Source-Credential",
                "Trove-Authoring-Job-ID", "Trove-Authoring-Review-SHA256"
            ],
            exposedHeaders: [.contentDisposition, "X-Recording-Content-Type"]
        )),
        at: .beginning
    )
}

private func configureObjectStorage(
    for app: Application, ephemeral: Bool, keycloak: KeycloakClient, sourceKeyring: SourceIdentityKeyring
) async throws {
    let refreshNotifications = try RefreshNotificationConfiguration.load(environment: ProcessInfo.processInfo.environment).map {
        try APNsRefreshTransport(application: app, configuration: $0)
    }
    let collectionCapacity = try CollectionCapacityConfiguration(environment: ProcessInfo.processInfo.environment)
    let providerConfiguration = try ProviderRuntimeConfiguration.load(environment: ProcessInfo.processInfo.environment)
    let recordingLimits = try RecordingTransferService.Limits(
        storedBytes: Environment.get("RECORDING_MAX_STORED_BYTES"),
        sourceBytes: Environment.get("RECORDING_MAX_SOURCE_BYTES"),
        leaseSeconds: Environment.get("RECORDING_UPLOAD_LEASE_SECONDS")
    )
    let directory = try DirectoryService.configured(for: app, invitations: .configured())
    func configureStorage(_ storage: any ObjectStorageProvider, validator: FHIRValidationClient) async throws {
        try await configureServices(
            for: app,
            storageProvider: storage,
            validator: validator,
            sourceKeyring: sourceKeyring,
            keycloak: keycloak,
            directory: directory,
            recordingLimits: recordingLimits,
            recordingDownloadByteLimit: Environment.get("RECORDING_MAX_DOWNLOAD_BYTES"),
            collectionCapacity: collectionCapacity,
            providerConfiguration: providerConfiguration,
            nativeReconciliationSettings: try .init(seconds: Environment.get("NATIVE_RECONCILIATION_LEASE_SECONDS")),
            refreshNotifications: refreshNotifications
        )
    }
    if ephemeral {
        app.logger.info("Configuring ephemeral UI-test object storage...")
        try await configureStorage(InMemoryObjectStorageProvider(), validator: FHIRValidationClient(application: app))
        return
    }

    app.logger.info("Connecting to S3 object storage...")
    let validator = try FHIRValidationClient(application: app)
    let storageProvider = try S3ObjectStorageProvider(application: app, config: S3ObjectStorageConfiguration())
    do {
        try await configureStorage(storageProvider, validator: validator)
    } catch {
        // The storage lifecycle is not registered yet; release the provider's own HTTP client.
        try? await storageProvider.shutdown()
        throw error
    }
    let storageService = app.grove[ObjectStorageService.self]
    app.lifecycle.use(ObjectStorageLifecycle(storageService: storageService))
    try await storageService.ensureBucketExists()
    app.logger.info("Object storage ready.")
}

private func configureTransports(for app: Application) throws {
    if app.environment.isServing {
        try InboundTransportConfiguration(
            environment: Environment.appEnvironment,
            certificateFile: Environment.get("TLS_CERTIFICATE_FILE"),
            privateKeyFile: Environment.get("TLS_PRIVATE_KEY_FILE"),
            logger: app.logger
        ).configure(app)
    }
    try OutboundTransportConfiguration(
        environment: Environment.appEnvironment,
        certificateAuthorityFile: Environment.get("TLS_CA_FILE")
    ).configure(app)
}

/// Configures the application: database, migrations, and (when serving) services and routes.
public func configure(_ app: Application) async throws {
    app.asyncCommands.use(CreateSourceIdentityKeyringCommand(), as: CreateSourceIdentityKeyringCommand.name)
    if app.environment.commandInput.arguments.first == CreateSourceIdentityKeyringCommand.name {
        return
    }
    let auditConfiguration = try AuditConfiguration(applicationRevision: Environment.get("APPLICATION_REVISION"))
    try configureTransports(for: app)
    app.asyncCommands.use(CleanupArtifactsCommand(auditConfiguration: auditConfiguration), as: "cleanup-artifacts")
    app.asyncCommands.use(TaskObservationDrainCommand(auditConfiguration: auditConfiguration), as: TaskObservationDrainCommand.name)
    app.asyncCommands.use(ReverseRetractionCommand(auditConfiguration: auditConfiguration), as: "reverse-retraction")
    app.asyncCommands.use(ProvisionInferenceCommand(auditConfiguration: auditConfiguration), as: ProvisionInferenceCommand.name)
    if Environment.appEnvironment == .development {
        app.asyncCommands.use(SeedTeamMembershipCommand(auditConfiguration: auditConfiguration), as: SeedTeamMembershipCommand.name)
    }
    let logger = app.logger
    let usesEphemeralServices = usesEphemeralUITestServices(app)
    let sourceKeyring = try configuredSourceIdentityKeyring(app, ephemeral: usesEphemeralServices)
    let keycloakConfig: KeycloakConfiguration? = app.environment.isServing ? .init() : nil
    // Validate the trusted token boundary before connecting services or accepting traffic.
    let tokenPolicy = try keycloakConfig?.tokenPolicy
    _ = try keycloakConfig?.platformAdminRole
    // A malformed list of initial teams prevents startup before services connect.
    let initialTeams = try InitialTeams.configured(for: app.environment, invitations: .configured())
    let keycloak = try keycloakConfig.map { try KeycloakClient(application: app, config: $0) }
    logger.info("Starting server configuration (\(Environment.appEnvironment))...")

    try await configureDatabases(for: app, ephemeral: usesEphemeralServices)
    // Accessing the database installs Fluent's default command first.
    app.asyncCommands.use(InitializeDatabaseCommand(), as: "migrate")

    guard app.environment.isServing else {
        return
    }
    guard let keycloakConfig, let tokenPolicy, let keycloak, let sourceKeyring else {
        throw ServerError.internalServerError("Token verification is not configured")
    }

    try await configureRetention(for: app)
    configureDevelopmentCORS(for: app)
    try await configureObjectStorage(for: app, ephemeral: usesEphemeralServices, keycloak: keycloak, sourceKeyring: sourceKeyring)
    try await configureTeams(for: app, initialTeams: initialTeams, ephemeral: usesEphemeralServices, keycloak: keycloak, audit: auditConfiguration)

    // Each realm signs with its own keys; a key of one realm never verifies a token of the other.
    let researcherKeys = try await KeycloakSigningKeys(initialJWKS: keycloak.fetchJWKS(of: .researcher)) {
        try await keycloak.fetchJWKS(of: .researcher)
    }
    let participantKeys = try await KeycloakSigningKeys(initialJWKS: keycloak.fetchJWKS(of: .participant)) {
        try await keycloak.fetchJWKS(of: .participant)
    }

    try await configureAuthenticatedRoutes(
        for: app,
        keycloak: keycloak,
        tokenPolicy: tokenPolicy,
        signingKeys: (researcher: researcherKeys, participant: participantKeys),
        audit: auditConfiguration
    )
    app.lifecycle.use(AuthoringRetentionLifecycle())
    await configureStudyExportWorker(for: app, keycloak: keycloakConfig, auditConfiguration: auditConfiguration)
    logger.info("Server configuration complete.")
}

/// Retention of account attribute observations and of the people recorded at sign-in.
private func configureRetention(for app: Application) async throws {
    try await AccountAttributeRetentionLifecycle.configure(for: app)
    app.lifecycle.use(ResearcherIdentityRetentionLifecycle())
}

/// The live role read and the role of platform administrators that tests supply in place of Keycloak.
struct PlatformAdministrationStandIn: Sendable {
    let authority: GrantorAuthorityProvider
    let role: String
}

/// Configures services and repositories.
func configureServices( // swiftlint:disable:this function_body_length
    for app: Application,
    storageProvider: any ObjectStorageProvider,
    validator: FHIRValidationClient,
    sourceKeyring: SourceIdentityKeyring,
    grantorAuthority: GrantorAuthorityProvider = .unavailable,
    platformAdministration: PlatformAdministrationStandIn? = nil,
    teamInvitations: TeamInvitationSettings? = nil,
    keycloak: KeycloakClient? = nil,
    directory: DirectoryService = DirectoryService(),
    clientPolicy: KeycloakClientPolicy = .production,
    recordingLimits: RecordingTransferService.Limits = .standard,
    recordingDownloadByteLimit: String? = nil,
    collectionCapacity: CollectionCapacityConfiguration = .standard,
    providerConfiguration: ProviderRuntimeConfiguration? = nil,
    studyCanonicalBase: String? = Environment.get("TROVE_STUDY_CANONICAL_BASE"),
    authoringExtractor: AuthoringExtractor? = nil,
    nativeReconciliationSettings: NativeReconciliationSettings? = nil,
    taskAssignmentSettings: TaskAssignmentSettings? = nil,
    providerRuntime: (@Sendable (AuthorizationService, StudyRepository) -> ProviderRuntime)? = nil,
    refreshNotifications: (any RefreshNotificationTransport)? = nil,
    scheduleRefresh: @escaping RefreshNotificationService.Schedule = RefreshNotificationService.inBackground,
    membershipRecovery: RecoveryMembershipMode = .inactive
) async throws {
    let bundles = try StudyBundleService(canonicalBase: studyCanonicalBase)
    let reconciliation = try nativeReconciliationSettings ?? NativeReconciliationSettings()
    let accountAttributes = try AccountAttributeSettings.configured()
    let taskAssignment = try taskAssignmentSettings ?? TaskAssignmentSettings(days: Environment.get("TASK_ASSIGNMENT_HORIZON_DAYS"))
    let storage = ObjectStorageService(provider: storageProvider)
    let recordings = RecordingTransferService(database: app.db(.psql), storage: storage, limits: recordingLimits, recovery: membershipRecovery)
    let downloads = try RecordingDownloadService(storage: storage, maximumByteCount: recordingDownloadByteLimit)
    let (authorization, invites) = try (configuredAuthorization(keycloak, grantorAuthority, platformAdministration), teamInvitations ?? .configured())
    let studies = StudyRepository(database: app.db(.psql))
    let studyService = try configuredStudyService(
        for: app, extractor: authoringExtractor, validator: validator, studies: studies, collectionCapacity: collectionCapacity
    )
    // Tests supply a runtime with fixed registrations; deployments configure it from the provider configuration.
    let providers = if let providerRuntime { providerRuntime(authorization, studies) } else { try await ProviderRuntime.configured(
        application: app,
        configuration: providerConfiguration,
        sourceKeyring: sourceKeyring,
        authorization: authorization,
        studies: studies,
        limits: collectionCapacity.admission,
        validator: validator
    ) }
    await app.grove.configure {
        reconciliation
        accountAttributes
        invites
        directory
        taskAssignment
        providers
        storage
        recordings
        downloads

        authorization
        DelegationService(clientPolicy: keycloak?.config.clientPolicy ?? clientPolicy, recovery: membershipRecovery)
        GroupService(recovery: membershipRecovery)
        studyService
        ComponentService()
        ComponentScheduleService()
        bundles
        StudyValidationService(validator: validator)
        InvitationCodeService(recovery: membershipRecovery)
        ProfileService()
        SourceBindingService(database: app.db(.psql), recovery: membershipRecovery)
        SourceInstallationService(database: app.db(.psql), keyring: sourceKeyring, recovery: membershipRecovery)
        ClinicalEventService(database: app.db(.psql), validator: validator, recordings: recordings, limits: collectionCapacity.admission)
        PublishedStudyService()
        EnrollmentService()
        ParticipantEnrollmentService(recovery: membershipRecovery)
        ConsentService()
        RefreshNotificationService(database: app.db(.psql), transport: refreshNotifications, logger: app.logger, schedule: scheduleRefresh)

        repositories(for: app, studies: studies)
    }
}

/// Live authority comes from Keycloak. Without it, tests supply the account read and the platform administration.
private func configuredAuthorization(
    _ keycloak: KeycloakClient?, _ grantorAuthority: GrantorAuthorityProvider, _ platformAdministration: PlatformAdministrationStandIn?
) throws -> AuthorizationService {
    guard let keycloak else {
        return AuthorizationService(
            grantorAuthority: grantorAuthority,
            platformAuthority: platformAdministration?.authority ?? .unavailable,
            platformAdminRole: platformAdministration?.role
        )
    }
    return AuthorizationService(
        grantorAuthority: keycloak.authorityProvider,
        platformAuthority: keycloak.platformAuthorityProvider,
        platformAdminRole: try keycloak.config.platformAdminRole
    )
}

private func configuredStudyService(
    for app: Application,
    extractor: AuthoringExtractor?,
    validator: FHIRValidationClient,
    studies: StudyRepository,
    collectionCapacity: CollectionCapacityConfiguration
) throws -> StudyService {
    try StudyService(
        authoringExtractor: extractor ?? AuthoringExtractor(client: app.http.client.shared),
        authoringValidator: validator,
        exportLeaseHeartbeat: DatabaseConfiguration.exportLeaseHeartbeat(for: app, studyDatabase: studies.database),
        exportLimits: collectionCapacity.export
    )
}

@ModuleBuilder
private func repositories(for app: Application, studies: StudyRepository) -> ModuleCollection {
    GroupRepository(database: app.db(.psql))
    studies
    ComponentRepository(database: app.db(.psql))
    ComponentScheduleRepository(database: app.db(.psql))
    InvitationCodeRepository(database: app.db(.psql))
    ProfileRepository(database: app.db(.psql))
    PublishedStudyRepository(database: app.db(.psql))
    EnrollmentRepository(database: app.db(.psql))
    ConsentRepository(database: app.db(.psql))
}

private func configureStudyExportWorker(
    for app: Application, keycloak: KeycloakConfiguration, auditConfiguration: AuditConfiguration
) async {
    let loop = StudyExportWorkerLoop(
        studies: app.grove[StudyService.self],
        identity: .init(
            participantRole: keycloak.participantRole,
            clientPolicy: keycloak.clientPolicy,
            auditConfiguration: auditConfiguration
        )
    )
    let command = StudyExportWorkerLifecycle.Serve(serve: await app.servers.asyncCommand, loop: loop)
    app.asyncCommands.use(command, as: "serve", isDefault: true)
    app.lifecycle.use(StudyExportWorkerLifecycle(loop: loop))
}

/// The base path prefix for all API routes, derived from the OpenAPI spec.
public let apiBasePath = try! String(Servers.Server1.url().path.dropFirst()) // swiftlint:disable:this force_try

private func configureAuthenticatedRoutes(
    for app: Application,
    keycloak: KeycloakClient,
    tokenPolicy: KeycloakTokenPolicy,
    signingKeys: (researcher: KeycloakSigningKeys, participant: KeycloakSigningKeys),
    audit: AuditConfiguration
) async throws {
    // A malformed revision file prevents startup before any route serves.
    let sourceRevision = try SourceRevision.load(directory: app.directory.workingDirectory)
    let inferenceConnections = try await InferenceServingConfiguration.configured(application: app)
    let auth = AuthMiddleware(
        researcherKeys: signingKeys.researcher,
        participantKeys: signingKeys.participant,
        tokenPolicy: tokenPolicy,
        participantRole: keycloak.config.participantRole,
        isTeamMember: { [database = app.db(.psql)] actor in try await TeamAuthority.isMember(actor, on: database) },
        logger: app.logger,
        auditConfiguration: audit,
        clientPolicy: keycloak.config.clientPolicy,
        identityClaim: app.grove[TeamInvitationSettings.self].identityClaim
    )
    try configureRoutes(
        for: app,
        middlewares: [ErrorMiddleware(logger: app.logger), auth],
        browserDownloads: .init(
            identity: .init(
                participantRole: keycloak.config.participantRole,
                clientPolicy: keycloak.config.clientPolicy,
                auditConfiguration: audit
            ),
            authorizeSession: keycloak.checkBrowserSession
        ),
        inferenceConnections: inferenceConnections,
        sourceRevision: sourceRevision
    )
}

/// Registers OpenAPI routes and the health endpoint.
public func configureRoutes(for app: Application, middlewares: [any ServerMiddleware]) throws {
    try configureRoutes(for: app, middlewares: middlewares, browserDownloads: .init())
}

func configureRoutes(
    for app: Application,
    middlewares: [any ServerMiddleware],
    browserDownloads: StudyExportBrowserDownloads.Configuration = .init(),
    inferenceConnections: InferenceConnectionHTTPRuntime? = nil,
    sourceRevision: SourceRevision? = nil,
    routePrefix: String? = nil
) throws {
    let controller = Controller(
        grove: app.grove,
        browserDownloads: .init(database: app.db, configuration: browserDownloads),
        inferenceConnections: inferenceConnections,
        sourceRevision: sourceRevision
    )
    let routes: any RoutesBuilder = routePrefix.map { app.grouped(PathComponent(stringLiteral: $0)) } ?? app
    let transport = VaporTransport(routesBuilder: routes)
    try controller.registerHandlers(
        on: transport,
        serverURL: try Servers.Server1.url(),
        configuration: .trove,
        middlewares: [InferenceCredentialCacheMiddleware()] + middlewares + [
            StudyExportBrowserForm(),
            ClinicalRequestBodyMiddleware(limits: app.grove[ClinicalEventService.self].limits),
            InferenceRequestBodyMiddleware(),
            UnknownMemberRequestBodyMiddleware()
        ]
    )

    guard routePrefix == nil else {
        return
    }
    let components = apiBasePath.split(separator: "/")
    app.get(components.map { PathComponent(stringLiteral: String($0)) } + ["health"]) { _ async in
        ["status": "ok"]
    }
}


struct ObjectStorageLifecycle: Vapor.LifecycleHandler {
    let storageService: ObjectStorageService

    func shutdownAsync(_ app: Application) async {
        do {
            try await storageService.shutdown()
        } catch {
            app.logger.error("Object storage shutdown failed")
        }
    }
}


/// The ephemeral UI-test database starts empty in this process, so the server gives the account named by
/// `TROVE_UI_TEST_TEAM_ADMIN` the administrator role of the team `TROVE_UI_TEST_TEAM` itself. Like the seed command, it
/// runs only in the development environment.
private func seedUITestTeam(_ app: Application, keycloak: KeycloakClient, audit: AuditConfiguration) async throws {
    guard Environment.appEnvironment == .development,
          let team = Environment.get("TROVE_UI_TEST_TEAM"), let account = Environment.get("TROVE_UI_TEST_TEAM_ADMIN") else {
        return
    }
    let member = try await keycloak.researcherAccount(named: account)
    _ = try await TeamMembershipSeed(database: app.db, auditContext: .developmentSeed(configuration: audit))
        .seed(team: team, member: member, role: .admin)
}

/// Seeds the UI-test team of the ephemeral services, then creates the initial teams that no earlier start provisioned.
/// The log names counts, not identities.
func configureTeams(
    for app: Application, initialTeams: InitialTeams?, ephemeral: Bool, keycloak: KeycloakClient?, audit: AuditConfiguration
) async throws {
    if ephemeral {
        guard let keycloak else { throw ServerError.internalServerError("Token verification is not configured") }
        try await seedUITestTeam(app, keycloak: keycloak, audit: audit)
    }
    guard let initialTeams else {
        return
    }
    let outcomes = try await initialTeams.provision(on: app.db, auditContext: .initialTeams(configuration: audit))
    let created = outcomes.filter { if case .created = $0 { true } else { false } }.count
    let existing = outcomes.filter { $0 == .existing }.count
    let earlier = outcomes.count - created - existing
    app.logger.info("Initial teams: \(created) created, \(existing) existing teams recorded, \(earlier) provisioned before.")
}

private func configuredSourceIdentityKeyring(_ app: Application, ephemeral: Bool) throws -> SourceIdentityKeyring? {
    guard app.environment.isServing else {
        return nil
    }
    if ephemeral {
        // This mode owns an ephemeral database; it never restores production identities.
        return try .init(currentKeyID: "ephemeral-ui-test", keys: ["ephemeral-ui-test": SymmetricKey(size: .bits256)])
    }
    return try SourceIdentityKeyring.load(file: Environment.get("SOURCE_IDENTITY_KEYRING_FILE") ?? "")
}
