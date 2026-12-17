//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import Logging
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Records each notification the server hands to APNs and answers with a configured outcome.
private actor RecordingNotificationTransport: RefreshNotificationTransport {
    private(set) var sent: [RefreshNotification] = []
    private var outcomes: [String: RefreshNotificationOutcome] = [:]
    private var beforeReply: (@Sendable (RefreshNotification) async -> Void)?

    nonisolated let scheduled = Mutex(0)

    func answer(_ outcome: RefreshNotificationOutcome, for token: String) {
        outcomes[token] = outcome
    }

    func inspect(_ callback: @escaping @Sendable (RefreshNotification) async -> Void) {
        beforeReply = callback
    }

    func send(_ notification: RefreshNotification) async -> RefreshNotificationOutcome {
        await beforeReply?(notification)
        sent.append(notification)
        return outcomes[notification.deviceToken] ?? .delivered
    }

    nonisolated func schedule(_ delivery: @escaping @Sendable () async -> Void) {
        scheduled.withLock { $0 += 1 }
        Task { await delivery() }
    }

    func waitForNotifications(_ count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while sent.count < count, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(sent.count >= count, "The server did not send the expected notifications")
    }
}


@Suite(.serialized)
struct RefreshNotificationTests {
    private static let subject = "refresh-notification-participant"
    private static let token = String(repeating: "ab", count: 32)

    @Test
    func withdrawalSendsOnlyAContentFreeBackgroundNotification() async throws {
        let transport = RecordingNotificationTransport()
        try await TestApp.withApp(token: .participant(subject: Self.subject), refreshNotifications: transport) { app, token in
            let studyID = try await Self.publishedStudy(on: app)
            try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            try await Self.register(Self.token, on: app, token: token)
            let enrollmentID = try await Self.enroll(studyID, on: app, token: token)
            try await transport.waitForNotifications(1)
            let identifier = try #require(UUID(uuidString: enrollmentID))
            await transport.answer(.failed, for: Self.token)
            await transport.inspect { _ in
                let persisted = try? await Enrollment.find(identifier, on: app.db)
                #expect(persisted?.withdrawnAt != nil)
            }
            try await app.test(.POST, "\(apiBasePath)/participant/enrollments/\(enrollmentID)/withdraw", beforeRequest: { $0.bearerAuth(token) }) {
                #expect($0.status == .ok)
            }
            try await transport.waitForNotifications(2)
            let sent = await transport.sent
            #expect(sent.count == 2)
            for notification in sent {
                #expect(notification.deviceToken == Self.token)
                #expect(notification.payload == Data(#"{"aps":{"content-available":1}}"#.utf8))
                #expect(notification.pushType == "background")
                #expect(notification.priority == 5)
                #expect(RefreshNotification.expirationHeader == "0")
                let payload = String(decoding: notification.payload, as: UTF8.self)
                #expect(!payload.contains(studyID.uuidString.lowercased()) && !payload.contains(enrollmentID.lowercased()))
            }
        }
    }

    @Test
    func revisionAdoptionNotifies() async throws {
        let transport = RecordingNotificationTransport()
        try await TestApp.withApp(token: .participant(subject: Self.subject), refreshNotifications: transport) { app, token in
            let group = try await GroupFixtures.createGroup(on: app.db)
            let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
            let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            let enrollment = Enrollment(participantId: try participant.requireId(), studyId: try study.requireId(), currentRevision: 1)
            try await enrollment.save(on: app.db)
            try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study.requireId())
            let target = try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study.requireId(), revision: 2)
            try await Self.register(Self.token, on: app, token: token)
            let enrollmentID = try enrollment.requireId().uuidString
            let presentation = try await ConsentRequestFixtures.presentation(on: app, enrollmentID: enrollmentID, token: token, revision: 2)
            let commandID = UUID()
            await transport.inspect { _ in
                let persisted = try? await Enrollment.find(UUID(uuidString: enrollmentID), on: app.db)
                #expect(persisted?.currentRevision == 2)
            }
            try await app.test(.POST, "\(apiBasePath)/participant/enrollments/\(enrollmentID)/consents", beforeRequest: { request in
                request.bearerAuth(token)
                try request.encodeMultipartConsentBody(
                    commandID: commandID,
                    enrollmentETag: presentation.enrollmentETag,
                    consentData: ["toggles": ["agree": true], "selects": [:], "signatures": [:]],
                    presentation: presentation.presentation,
                    reviewedRevision: presentation.revision,
                    reviewedBundleSha256: target.bundleDigest
                )
            }) { #expect($0.status == .created) }
            try await transport.waitForNotifications(1)
            #expect(await transport.sent.map(\.deviceToken) == [Self.token])
        }
    }

    @Test
    func rejectedTokensAreRemovedAndFailuresNeverAffectTheCommand() async throws {
        let transport = RecordingNotificationTransport()
        let stale = String(repeating: "cd", count: 32), failing = String(repeating: "ef", count: 32)
        await transport.answer(.invalidDeviceToken, for: stale)
        await transport.answer(.failed, for: failing)
        try await TestApp.withApp(token: .participant(subject: Self.subject), refreshNotifications: transport) { app, token in
            let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            for device in [Self.token, stale, failing] { try await Self.register(device, on: app, token: token) }
            let service = app.grove[RefreshNotificationService.self]
            await service.deliver(to: try participant.requireId())
            #expect(Set(await transport.sent.map(\.deviceToken)) == [Self.token, stale, failing])
            #expect(try await Self.tokens(on: app) == [Self.token, failing])
        }
    }

    @Test(arguments: [false, true])
    func lateRejectionCannotDeleteTheCurrentRegistration(badDeviceToken: Bool) async throws {
        let transport = RecordingNotificationTransport()
        try await TestApp.withApp(token: .participant(subject: Self.subject), refreshNotifications: transport) { app, token in
            let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            try await Self.register(Self.token, on: app, token: token)
            await transport.inspect { _ in
                do {
                    try await Self.register(Self.token, on: app, token: token)
                    let outcome: RefreshNotificationOutcome = badDeviceToken ? .invalidDeviceToken : .unregistered(at: Date())
                    await transport.answer(outcome, for: Self.token)
                } catch {
                    Issue.record("Could not renew the synthetic device registration")
                }
            }
            await app.grove[RefreshNotificationService.self].deliver(to: try participant.requireId())
            #expect(await transport.sent.count == 1)
            #expect(try await Self.tokens(on: app) == [Self.token])
        }
    }

    @Test
    func invalidationRemovesOnlyRegistrationsAtOrBeforeItsTimestamp() async throws {
        let transport = RecordingNotificationTransport()
        let cutoff = Date(timeIntervalSince1970: 1_700_000_000.125)
        try await TestApp.withApp(token: .participant(subject: Self.subject), refreshNotifications: transport) { app, _ in
            let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            let id = try participant.requireId()
            for (index, offset) in [-1.0, 0.0, 1.0].enumerated() {
                let device = String(format: "%064x", index + 1)
                try await Self.insertDevice(device, participantID: id, on: app, registeredAt: cutoff.addingTimeInterval(offset))
                await transport.answer(.unregistered(at: cutoff), for: device)
            }
            await app.grove[RefreshNotificationService.self].deliver(to: id)
            #expect(await transport.sent.count == 3)
            #expect(try await Self.tokens(on: app) == [String(format: "%064x", 3)])
        }
    }

    @Test
    func registrationMovesATokenAndKeepsTheNewestSixteen() async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            let devices = (0..<17).map { String(format: "%064x", $0 + 1) }
            for device in devices { try await Self.register(device, on: app, token: token) }
            #expect(try await Self.tokens(on: app) == Set(devices.dropFirst()))
            try await app.test(.POST, "\(apiBasePath)/participant/notification-registrations", beforeRequest: { request in
                request.bearerAuth(token)
                try request.encodeJSONBody(["deviceToken": "NOT-HEX"])
            }) { #expect($0.status == .badRequest) }
        }
        try await TestApp.withApp(token: .participant(subject: "second-account")) { app, token in
            let first = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            let second = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "second-account")
            try await Self.insertDevice(Self.token, participantID: try first.requireId(), on: app)
            try await Self.register(Self.token, on: app, token: token)
            let sql = try #require(app.db as? any SQLDatabase)
            let rows = try await sql.raw("SELECT participant_id FROM notification_devices").all()
            #expect(try rows.map { try $0.decode(column: "participant_id", as: UUID.self) } == [try second.requireId()])
        }
    }

    @Test
    func withoutConfigurationRegistrationSucceedsAndNothingIsSent() async throws {
        try await TestApp.withApp(token: .participant(subject: Self.subject)) { app, token in
            let studyID = try await Self.publishedStudy(on: app)
            let participant = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            try await Self.register(Self.token, on: app, token: token)
            let enrollmentID = try await Self.enroll(studyID, on: app, token: token)
            try await app.test(.POST, "\(apiBasePath)/participant/enrollments/\(enrollmentID)/withdraw", beforeRequest: { $0.bearerAuth(token) }) {
                #expect($0.status == .ok)
            }
            let service = app.grove[RefreshNotificationService.self]
            #expect(service.transport == nil)
            await service.deliver(to: try participant.requireId())
            #expect(try await Self.tokens(on: app) == [Self.token])
        }
    }

    @Test
    func configurationRequiresBothFilesAndValidSettings() throws {
        #expect(try RefreshNotificationConfiguration.load(environment: [:]) == nil)
        #expect(throws: RefreshNotificationConfiguration.Failure.invalidConfiguration) {
            try RefreshNotificationConfiguration.load(environment: ["APNS_CONFIGURATION_FILE": "/nonexistent"])
        }
        let key = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let valid = Data(#"{"version":1,"keyID":"ABC123DEFG","teamID":"TEAM123456","topic":"org.troveplatform.app","environment":"sandbox"}"#.utf8)
        let configuration = try RefreshNotificationConfiguration(configuration: valid, privateKey: key)
        #expect(configuration.environment.endpoint == "https://api.sandbox.push.apple.com")
        #expect(configuration.topic == "org.troveplatform.app")
        for invalid in [
            #"{"version":2,"keyID":"ABC123DEFG","teamID":"TEAM123456","topic":"org.troveplatform.app","environment":"sandbox"}"#,
            #"{"version":1,"keyID":"short","teamID":"TEAM123456","topic":"org.troveplatform.app","environment":"sandbox"}"#,
            #"{"version":1,"keyID":"ABC123DEFG","teamID":"TEAM123456","topic":"app","environment":"sandbox"}"#,
            #"{"version":1,"keyID":"ABC123DEFG","teamID":"TEAM123456","topic":"org.troveplatform.app","environment":"staging"}"#
        ] {
            #expect(throws: RefreshNotificationConfiguration.Failure.invalidConfiguration) {
                try RefreshNotificationConfiguration(configuration: Data(invalid.utf8), privateKey: key)
            }
        }
        #expect(throws: RefreshNotificationConfiguration.Failure.invalidConfiguration) {
            try RefreshNotificationConfiguration(configuration: valid, privateKey: Data("not a key".utf8))
        }
    }

    @Test
    func configurationFilesAreReadWithFileProtection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = directory.appendingPathComponent("apns.json"), key = directory.appendingPathComponent("apns.p8")
        try Data(#"{"version":1,"keyID":"ABC123DEFG","teamID":"TEAM123456","topic":"org.troveplatform.app","environment":"production"}"#.utf8)
            .write(to: settings)
        try Data(P256.Signing.PrivateKey().pemRepresentation.utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settings.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
        let environment = ["APNS_CONFIGURATION_FILE": settings.path, "APNS_KEY_FILE": key.path]
        #expect(throws: RefreshNotificationConfiguration.Failure.invalidConfiguration) {
            try RefreshNotificationConfiguration.load(environment: environment)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let loaded = try #require(try RefreshNotificationConfiguration.load(environment: environment))
        #expect(loaded.environment.endpoint == "https://api.push.apple.com")
    }
}


extension RefreshNotificationTests {
    private static var owner: AuthContext { owner(subject: subject) }

    private static func hasRevocation(_ id: UUID, source: Bool, on database: any SQLDatabase) async throws -> Bool {
        let table = SQLIdentifier(source ? "source_bindings" : "source_installations")
        let column = SQLIdentifier(source ? "id" : "registration_id")
        return try await database.raw("SELECT revoked_at FROM \(table) WHERE \(column) = \(bind: id)")
            .first()?
            .decode(column: "revoked_at", as: Date?.self) != nil
    }

    private static func expectRedactedRegistrationMetadata(_ entries: [Logger.Metadata], privateValues: [String]) {
        let inserts = entries.filter { $0["sql"]?.description.contains("INSERT INTO notification_devices") == true }
        #expect(inserts.count == 2)
        for entry in inserts {
            guard case .array(let binds)? = entry["binds"] else {
                Issue.record("Registration query did not record structured binds")
                continue
            }
            let redacted = binds.contains(.string("[redacted]"))
            #expect(redacted)
        }
        // Keep captured bind values out of assertion output, including on a regression.
        let leaked = entries.contains { fields in
            let serialized = fields.description.lowercased()
            return privateValues.contains { serialized.contains($0) }
        }
        #expect(!leaked)
    }

    private static func owner(subject: String) -> AuthContext {
        AuthContext(
            issuer: TestApp.participantIssuer,
            subject: subject,
            email: "owner@example.test",
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
    }

    private static func register(_ deviceToken: String, on app: Application, token: String?) async throws {
        try await app.test(.POST, "\(apiBasePath)/participant/notification-registrations", beforeRequest: { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(["deviceToken": deviceToken])
        }) { #expect($0.status == .noContent) }
    }

    private static func publishedStudy(on app: Application) async throws -> UUID {
        let group = try await GroupFixtures.createGroup(on: app.db)
        let study = try await StudyFixtures.createStudy(on: app.db, groupId: group.requireId())
        try await PublishedStudyFixtures.createPublishedStudy(on: app.db, studyId: study.requireId())
        return try study.requireId()
    }

    private static func enroll(_ studyID: UUID, on app: Application, token: String?) async throws -> String {
        var identifier = ""
        try await app.test(.POST, "\(apiBasePath)/participant/studies/\(studyID)/enrollments", beforeRequest: { request in
            request.bearerAuth(token)
            try request.encodeJSONBody([String: String]())
        }) { response in
            try #require(response.status == .created)
            identifier = try response.content.decode(Components.Schemas.EnrollmentResponse.self).id
        }
        return identifier
    }

    private static func tokens(on app: Application) async throws -> Set<String> {
        let sql = try #require(app.db as? any SQLDatabase)
        return try Set(await sql.raw("SELECT device_token FROM notification_devices").all().map {
            try $0.decode(column: "device_token", as: String.self)
        })
    }

    private static func insertDevice(_ deviceToken: String, participantID: UUID, on app: Application, registeredAt: Date = Date()) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("""
            INSERT INTO notification_devices (id, participant_id, device_token, registered_at)
            VALUES (\(bind: UUID()), \(bind: participantID), \(bind: deviceToken), \(bind: registeredAt))
            """)
            .run()
    }
}


extension RefreshNotificationTests {
    @Test(arguments: [true, false], [true, false])
    func revocationWakeRequiresACommittedTransition(revokeSource: Bool, failAudit: Bool) async throws {
        let transport = RecordingNotificationTransport()
        try await TestApp.withApp(
            token: .participant(subject: Self.subject),
            scheduleRefresh: { @Sendable delivery in transport.schedule(delivery) },
            refreshNotifications: transport
        ) { app, token in
            try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            try await Self.register(Self.token, on: app, token: token)
            let registration = UUID()
            let source = try await AuthContext.$current.withValue(Self.owner) {
                try await SourceBindingService(database: app.db).registerSource(registrationID: registration)
            }
            let identifier = revokeSource ? source.id : registration
            let collection = revokeSource ? "sources" : "source-installations"
            let path = "\(apiBasePath)/participant/\(collection)/\(identifier)/revoke"
            let sql = try #require(app.db as? any SQLDatabase)
            if failAudit {
                let action: AuditEvent.Action = revokeSource ? .sourceRevoked : .sourceInstallationRevoked
                try await TaskCompletionFixture.failAudit(action, on: app)
            }
            await transport.inspect { _ in
                let committed = try? await Self.hasRevocation(identifier, source: revokeSource, on: sql)
                #expect(committed == true)
            }
            let first = try await app.sendRequest(.POST, path, beforeRequest: { $0.bearerAuth(token) })
            #expect(first.status == (failAudit ? .internalServerError : .ok))
            #expect(try await Self.hasRevocation(identifier, source: revokeSource, on: sql) == !failAudit)
            if !failAudit {
                try await transport.waitForNotifications(1)
                let replay = try await app.sendRequest(.POST, path, beforeRequest: { $0.bearerAuth(token) })
                #expect(replay.status == .ok)
            }
            let scheduled = transport.scheduled.withLock { $0 }
            #expect(scheduled == (failAudit ? 0 : 1))
        }
    }

    @Test
    func registrationAndDeliveryRedactTokenAndIdentityInStructuredDebugLogs() async throws {
        let capture = RegistrationLog.Capture()
        let logger = Logger(label: "notification-registration-test") { _ in RegistrationLog(capture: capture) }
        try await TestApp.withApp(logger: logger) { app, _ in
            let first = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: Self.subject)
            let second = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "second-account")
            capture.entries.withLock { $0.removeAll() }
            let database = app.db
            let transport = RecordingNotificationTransport()
            let service = RefreshNotificationService(database: database, transport: transport, logger: logger)
            let syntheticToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            for participant in [first, second] {
                let subject = participant.identityProviderId
                try await AuthContext.$current.withValue(Self.owner(subject: subject)) {
                    try await service.register(deviceToken: syntheticToken)
                }
            }
            await service.deliver(to: try second.requireId())
            #expect(await transport.sent.count == 1)
            let privateValues = [
                syntheticToken, TestApp.participantIssuer, first.identityProviderId, second.identityProviderId,
                try first.requireId().uuidString, try second.requireId().uuidString
            ].map { $0.lowercased() }

            Self.expectRedactedRegistrationMetadata(capture.entries.withLock { $0 }, privateValues: privateValues)
            let sql = try #require(database as? any SQLDatabase)
            let rows = try await sql.raw("SELECT participant_id, device_token FROM notification_devices").all()
            let row = try #require(rows.first)
            #expect(rows.count == 1)
            #expect(try row.decode(column: "participant_id", as: UUID.self) == second.requireId())
            let storedTokenMatches = try row.decode(column: "device_token", as: String.self) == syntheticToken
            #expect(storedTokenMatches)
        }
    }
}


extension RefreshNotificationTests {
    private struct RegistrationLog: LogHandler {
        final class Capture: Sendable {
            let entries = Mutex<[Logger.Metadata]>([])
        }

        let capture: Capture
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .debug

        func log(event: LogEvent) {
            guard event.level == .debug else {
                return
            }
            let fields = metadata.merging(event.metadata ?? [:]) { _, event in event }
            capture.entries.withLock { $0.append(fields) }
        }

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
    }
}
