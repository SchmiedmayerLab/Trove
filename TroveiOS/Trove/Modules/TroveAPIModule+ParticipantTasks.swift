//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
//

import Foundation
import OpenAPIRuntime
import TroveAPIClient
import TroveParticipant


extension Notification.Name {
    static let participantTasksDidChange = Self("participantTasksDidChange")
}


extension TroveAPIModule {
    struct ParticipantTaskStatus {
        let assignment: Components.Schemas.ParticipantTaskOccurrence?
        let outcome: TaskOutcomeStatus?
        /// Whether the task can start only after the enrollment's pending consent is answered.
        let awaitsConsent: Bool
    }

    func savedTaskStudies(for session: KeycloakSessionSnapshot) async throws -> [SavedTaskStudy] {
        try validateSession(session)
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let directory = try HealthDataStorage.directory(for: participantDeliveryScope(for: session), root: root)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return []
        }
        return try await withParticipantJournal(for: session) { journal, scope, root in
            let directory = try HealthDataStorage.directory(for: scope, root: root)
            let state = try await journal.collectionState()
            return try participantSnapshots(in: directory, state: state).compactMap(\.study)
                .sorted { ($0.title, $0.id.uuidString) < ($1.title, $1.id.uuidString) }
        }
    }

    func synchronizeParticipantTaskReminderSession(for session: KeycloakSessionSnapshot?) async {
        await participantTaskReminders.synchronizeSession(session) { self.sessionSnapshot == session }
    }

    /// Rebuilds notifications from committed state, including when the last run ended immediately after a save.
    func reconcileParticipantTaskReminders(for session: KeycloakSessionSnapshot) async throws {
        try validateSession(session)
        NotificationCenter.default.post(name: .participantTasksDidChange, object: nil)
        await synchronizeParticipantTaskReminderSession(for: session)
        try validateSession(session)
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let directory = try HealthDataStorage.directory(for: participantDeliveryScope(for: session), root: root)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return
        }
        try await withParticipantJournal(for: session) { journal, scope, root in
            let directory = try HealthDataStorage.directory(for: scope, root: root)
            let snapshots = try participantSnapshots(in: directory, state: try await journal.collectionState())
            let outcomes = try await journal.recordedTaskOutcomeIDs(expectedScope: scope)
            try await participantTaskReminders.reconcile(snapshots.flatMap(\.items), excluding: outcomes) {
                (try? self.validateSession(session)) != nil
            }
        }
    }

    func enableParticipantTaskReminders(for session: KeycloakSessionSnapshot) async throws -> Bool {
        let granted = try await participantTaskReminders.requestAuthorization {
            (try? self.validateSession(session)) != nil
        }
        if granted {
            try await reconcileParticipantTaskReminders(for: session)
        }
        try validateSession(session)
        return granted
    }

    private func participantSnapshots(
        in directory: URL, state: ParticipantCollectionState
    ) throws -> [ParticipantTaskSnapshot] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.compactMap { file in
            guard file.lastPathComponent.hasPrefix("tasks-"), file.pathExtension == "json",
                  let snapshot = try ParticipantTaskSnapshot.read(from: file), let study = snapshot.study,
                  file.lastPathComponent == "tasks-\(study.enrollment.uuidString.lowercased()).json",
                  !state.isStopped(study.enrollment) else {
                return nil
            }
            return snapshot
        }
    }

    /// Foreground recovery uses current enrollment and assignment authority before replaying anything.
    func recoverParticipantTasks(for session: KeycloakSessionSnapshot) async throws {
        let saved = try await savedTaskStudies(for: session)
        guard !saved.isEmpty else {
            return
        }
        let client = try requireClient(for: session)
        let enrollments = try await client.getParticipantEnrollments(.init()).ok.body.json
        try validateSession(session)
        for study in saved {
            try Task.checkCancellation()
            guard let enrollment = enrollments.first(where: {
                UUID(uuidString: $0.id) == study.enrollment && UUID(uuidString: $0.studyId) == study.study
            }) else {
                continue
            }
            do {
                if enrollment.withdrawnAt != nil {
                    try await stopCollection(enrollmentId: study.enrollment.uuidString, for: session)
                    continue
                }
                try await refreshParticipantTasks(study: study, for: session)
                try await recoverPendingOutcomes(for: study, enrollmentEnd: enrollment.endsAt, session: session)
            } catch {
                try Task.checkCancellation()
                try validateSession(session)
                // Keep the saved snapshot and requests on an interrupted fetch. Continue with the other saved studies.
            }
        }
    }

    private func recoverPendingOutcomes(
        for study: SavedTaskStudy, enrollmentEnd: Date?, session: KeycloakSessionSnapshot
    ) async throws {
        // Rotate across foreground passes without loading multiple response bodies or changing the durable queue.
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard enrollmentEnd.map({ Date() < $0 }) ?? true else {
                return
            }
            let pending: TaskOutcomeCommand? = try await withParticipantJournal(for: session) { journal, scope, _ in
                if taskRecoverySession != session {
                    taskRecoverySession = session
                    taskRecoveryAttempts.removeAll()
                }
                let attempted = taskRecoveryAttempts[study.enrollment, default: []]
                let pending = try await journal.pendingTaskOutcomes(
                    expectedScope: scope, enrollment: study.enrollment, excluding: attempted, limit: 1
                ).first
                if let pending {
                    taskRecoveryAttempts[study.enrollment, default: []].insert(pending.taskID)
                } else {
                    taskRecoveryAttempts.removeValue(forKey: study.enrollment)
                }
                return pending
            }
            guard let pending else {
                return
            }
            do {
                try await sendParticipantOutcome(
                    pending, study: study.study, for: session, automatically: true, before: enrollmentEnd
                )
            } catch {
                try Task.checkCancellation()
                try validateSession(session)
                // The journal retains unacknowledged commands for a later foreground pass.
            }
        }
    }

    /// Reads the last complete snapshot. A partially fetched page series is never cached.
    func cachedParticipantTasks(
        enrollment: UUID, for session: KeycloakSessionSnapshot
    ) async throws -> ParticipantTaskSnapshot? {
        try await withParticipantJournal(for: session) { journal, scope, root in
            guard try await !journal.collectionState().isStopped(enrollment) else {
                throw DeliveryJournalError.sourceRevoked
            }
            let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
            let cached = try ParticipantTaskSnapshot.read(from: file)
            let retained = try await journal.retainedTaskAssignments(enrollment: enrollment, expectedScope: scope)
            return cached == nil && retained.isEmpty ? nil : visibleTaskSnapshot(cached, retained: retained)
        }
    }

    func refreshParticipantTasks(
        study: SavedTaskStudy, for session: KeycloakSessionSnapshot
    ) async throws {
        let enrollment = study.enrollment
        let token = try await withParticipantJournal(for: session) { journal, scope, root in
            guard try await !journal.collectionState().isStopped(enrollment) else {
                throw DeliveryJournalError.sourceRevoked
            }
            let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
            return try ParticipantTaskSnapshot.read(from: file)?.refreshToken
        }
        var snapshot: ParticipantTaskSnapshot
        do {
            snapshot = try await fetchParticipantTaskSnapshot(enrollment: enrollment, for: session)
        } catch ParticipantTasksError.rejected(410) {
            snapshot = try await fetchParticipantTaskSnapshot(enrollment: enrollment, for: session)
        }
        snapshot.study = study
        snapshot.refreshToken = token
        try await withParticipantJournal(for: session) { journal, scope, root in
            guard try await !journal.collectionState().isStopped(enrollment) else {
                throw DeliveryJournalError.sourceRevoked
            }
            try validateSession(session)
            let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
            let cached = try ParticipantTaskSnapshot.read(from: file)
            guard cached?.refreshToken == token else {
                throw CancellationError()
            }
            if (cached?.version ?? 0) <= snapshot.version {
                try saveTaskSnapshot(snapshot, at: file)
            }
        }
        try? await reconcileParticipantTaskReminders(for: session)
    }

    func invalidateTaskSnapshot(
        study: SavedTaskStudy, after receipt: Components.Schemas.ConsentRecordResponse, scope: DeliveryScope, root: URL
    ) throws {
        let file = try participantTaskCache(enrollment: study.enrollment, scope: scope, root: root)
        var cached = try ParticipantTaskSnapshot.read(from: file) ?? .init(version: 0, items: [])
        // Elapsed windows and recorded outcomes remain history. Retained commands live in the journal.
        cached.items.removeAll {
            $0.state == .assigned && $0.revision < receipt.revision && ($0.cutoffAt.map { receipt.createdAt < $0 } ?? true)
        }
        cached.study = study
        cached.refreshToken = UUID()
        cached.invalidatedForRevision = max(cached.invalidatedForRevision ?? 0, receipt.revision)
        try saveTaskSnapshot(cached, at: file)
    }

    private func saveTaskSnapshot(_ snapshot: ParticipantTaskSnapshot, at file: URL) throws {
        try JSONEncoder().encode(snapshot).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func fetchParticipantTaskSnapshot(
        enrollment: UUID, for session: KeycloakSessionSnapshot
    ) async throws -> ParticipantTaskSnapshot {
        var items: [String: Components.Schemas.ParticipantTaskOccurrence] = [:]
        var cursor: String?
        var seenCursors = Set<String>()
        var watermark: Int64?
        repeat {
            try Task.checkCancellation()
            let page = try await participantTaskPage(enrollment: enrollment, cursor: cursor, for: session)
            guard watermark == nil || page.snapshotVersion == watermark else {
                throw ParticipantTasksError.invalidSnapshot
            }
            watermark = page.snapshotVersion
            for item in page.items {
                guard UUID(uuidString: item.enrollmentId) == enrollment else { throw ParticipantTasksError.invalidSnapshot }
                items[item.id] = item
            }
            for id in page.invalidated { items.removeValue(forKey: id) }
            if let next = page.nextCursor, !seenCursors.insert(next).inserted {
                throw ParticipantTasksError.invalidSnapshot
            }
            cursor = page.nextCursor
            guard (cursor == nil) == (page.checkpoint != nil) else { throw ParticipantTasksError.invalidSnapshot }
        } while cursor != nil

        guard let watermark else { throw ParticipantTasksError.invalidSnapshot }
        return ParticipantTaskSnapshot(
            version: watermark,
            items: items.values.sorted { ($0.dueAt, $0.id) < ($1.dueAt, $1.id) }
        )
    }

    private func participantTaskPage(
        enrollment: UUID, cursor: String?, for session: KeycloakSessionSnapshot
    ) async throws -> Components.Schemas.ParticipantTaskPage {
        let client = try requireClient(for: session)
        let response = try await client.getParticipantTasks(.init(
            path: .init(enrollmentId: enrollment.uuidString.lowercased()),
            query: .init(cursor: cursor)
        ))
        try validateSession(session)
        switch response {
        case .ok(let result): return try result.body.json
        case .serviceUnavailable: throw ParticipantTasksError.rejected(status: 503)
        case .default(let status, _): throw ParticipantTasksError.rejected(status: status)
        }
    }

    /// Cache the exact bundle for the assignment or for its already retained offline session.
    func prepareParticipantTask(
        _ assignment: Components.Schemas.ParticipantTaskOccurrence, study: UUID, for session: KeycloakSessionSnapshot
    ) async throws -> (questionnaire: Data, retainedSession: OfflineTaskSession?) {
        guard let enrollment = UUID(uuidString: assignment.enrollmentId) else {
            throw ParticipantTaskRuntime.Failure.invalidAssignment
        }
        let retained = try await withParticipantJournal(for: session) { journal, scope, root in
            try requireOpenAssignment(assignment, scope: scope, root: root)
            return try await journal.offlineTaskSession(id: assignment.id, enrollment: enrollment, expectedScope: scope)
        }
        let pinned = retained?.assignment ?? assignment
        guard let revision = UInt(exactly: pinned.revision) else { throw ParticipantTaskRuntime.Failure.invalidAssignment }
        let pin = try StudyBundleStore.Acknowledgment(studyID: study, revision: revision, bundleSHA256: pinned.bundleSha256)
        let account = StudyBundleStore.Account(issuer: session.issuer, subject: session.subject)
        let store = try participantBundleDownloadStore(for: session)
        let questionnaire = try await store.installTaskQuestionnaire(for: pinned, account: account, acknowledgment: pin)
        try validateSession(session)
        return (questionnaire, retained)
    }

    func openParticipantTask(
        _ assignment: Components.Schemas.ParticipantTaskOccurrence,
        study: UUID,
        language: LanguageTag,
        for session: KeycloakSessionSnapshot
    ) async throws -> ParticipantTaskRuntime.Instrument {
        try await withParticipantJournal(for: session) { journal, scope, root in
            try requireOpenAssignment(assignment, scope: scope, root: root)
            let store = try participantBundleStore(root: root, scope: scope) { _, _ in
                throw ParticipantTaskRuntime.Failure.questionnaireNotInstalled
            }
            let runtime = try ParticipantTaskRuntime(store: store, journal: journal, scope: scope)
            return try await runtime.open(assignment, study: study, language: language, at: Date())
        }
    }

    func cachedParticipantTaskStatus(
        id: String, enrollmentID: String, for session: KeycloakSessionSnapshot
    ) async throws -> ParticipantTaskStatus {
        guard let enrollment = UUID(uuidString: enrollmentID) else {
            throw ParticipantTaskRuntime.Failure.invalidAssignment
        }
        return try await withParticipantJournal(for: session) { journal, scope, root in
            let outcome = try await journal.taskOutcomeStatus(id: id, enrollment: enrollment, expectedScope: scope)
            let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
            let assignment = try ParticipantTaskSnapshot.read(from: file)?.items.first { $0.id == id }
            // A session that already started continues while the enrollment's consent is being sent.
            let isStarted = try await journal.startedTaskSession(id: id, enrollment: enrollment, expectedScope: scope)
            let hasPendingConsent = try await journal.pendingConsentIdentity(for: enrollment, expectedScope: scope) != nil
            return .init(assignment: assignment, outcome: outcome, awaitsConsent: !isStarted && hasPendingConsent)
        }
    }

    /// Stage before upload so a lost connection leaves an exact retry in the account's journal.
    func stageParticipantOutcome(
        _ outcome: TaskOutcomeCommand.Payload,
        for instrument: ParticipantTaskRuntime.Instrument,
        command: UUID,
        session: KeycloakSessionSnapshot
    ) async throws -> TaskOutcomeCommand {
        let staged = try await withParticipantJournal(for: session) { journal, scope, root in
            try requireOpenAssignment(instrument.session.assignment, scope: scope, root: root)
            return try await journal.stageTaskOutcome(outcome, for: instrument.session, idempotencyKey: command, expectedScope: scope)
        }
        Task { try? await reconcileParticipantTaskReminders(for: session) }
        return staged
    }

    func sendParticipantOutcome(
        _ command: TaskOutcomeCommand,
        study: UUID,
        for session: KeycloakSessionSnapshot,
        automatically: Bool = false,
        before enrollmentEnd: Date? = nil
    ) async throws {
        let changed = try await withParticipantJournal(for: session) { journal, scope, root in
            guard enrollmentEnd.map({ Date() < $0 }) ?? true else {
                throw ParticipantTasksError.assignmentClosed
            }
            guard let enrollment = UUID(uuidString: command.session.assignment.enrollmentId) else {
                throw ParticipantTaskRuntime.Failure.invalidAssignment
            }
            let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
            let snapshot = try ParticipantTaskSnapshot.read(from: file)
            if automatically, snapshot == nil || snapshot?.invalidatedForRevision != nil {
                throw ParticipantTasksError.invalidSnapshot
            }
            let current = snapshot?.items.first { $0.id == command.taskID }
            let terminal = current.map { $0.state != .assigned } ?? false
            guard automatically || !terminal else {
                throw ParticipantTasksError.assignmentClosed
            }
            let client = try requireClient(for: session, before: enrollmentEnd)
            let transport = OfflineTaskTransport(client: client, scope: scope) { checked in
                guard checked == scope else { throw ParticipantTaskRuntime.Failure.invalidAccount }
                try await self.validateSession(session)
            }
            do {
                if terminal {
                    return try await transport.recoverReceipt(for: command, from: journal) != nil
                }
                // A removed assignment can still have a valid historically authored command.
                _ = try await transport.deliver(command, study: study, from: journal)
                return true
            } catch OfflineTaskTransport.Failure.sessionSuperseded {
                return true
            }
        }
        if changed {
            NotificationCenter.default.post(name: .participantTasksDidChange, object: nil)
        }
    }

    func withParticipantJournal<Value>(
        for session: KeycloakSessionSnapshot,
        _ operation: (EventDeliveryJournal, DeliveryScope, URL) async throws -> Value
    ) async throws -> Value {
        guard let result = try await withOptionalParticipantJournal(for: session, create: true, operation) else {
            throw EventDeliveryJournal.JournalError.corruptJournal
        }
        return result
    }

    func withOptionalParticipantJournal<Value>(
        for session: KeycloakSessionSnapshot,
        create: Bool,
        _ operation: (EventDeliveryJournal, DeliveryScope, URL) async throws -> Value
    ) async throws -> Value? {
        try await deliveryJournalGate.withAccess {
            try validateSession(session)
            let scope = participantDeliveryScope(for: session)
            let root = try participantApplicationSupport()
            guard let journal = try await HealthDataStorage.open(scope: scope, root: root, create: create) else {
                try validateSession(session)
                return nil
            }
            let result: Value
            do {
                try Task.checkCancellation()
                try validateSession(session)
                result = try await operation(journal, scope, root)
            } catch {
                await journal.close()
                throw error
            }
            await journal.close()
            try validateSession(session)
            return result
        }
    }

    private func participantDeliveryScope(for session: KeycloakSessionSnapshot) -> DeliveryScope {
        .init(backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject)
    }

    private func participantApplicationSupport() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }

    private func visibleTaskSnapshot(
        _ snapshot: ParticipantTaskSnapshot?, retained: [Components.Schemas.ParticipantTaskOccurrence]
    ) -> ParticipantTaskSnapshot {
        var items = Dictionary(uniqueKeysWithValues: retained.map { retained in
            var history = retained
            history.state = .cancelled
            return (history.id, history)
        })
        for item in snapshot?.items ?? [] { items[item.id] = item }
        return ParticipantTaskSnapshot(
            version: snapshot?.version ?? 0,
            items: items.values.sorted { ($0.dueAt, $0.id) < ($1.dueAt, $1.id) },
            study: snapshot?.study
        )
    }

    private func requireOpenAssignment(
        _ assignment: Components.Schemas.ParticipantTaskOccurrence, scope: DeliveryScope, root: URL
    ) throws {
        guard let current = try cachedAssignment(assignment, scope: scope, root: root),
              current.state == .assigned, current.version == assignment.version else {
            throw ParticipantTasksError.assignmentClosed
        }
    }

    private func cachedAssignment(
        _ assignment: Components.Schemas.ParticipantTaskOccurrence, scope: DeliveryScope, root: URL
    ) throws -> Components.Schemas.ParticipantTaskOccurrence? {
        guard let enrollment = UUID(uuidString: assignment.enrollmentId) else {
            throw ParticipantTaskRuntime.Failure.invalidAssignment
        }
        let file = try participantTaskCache(enrollment: enrollment, scope: scope, root: root)
        return try ParticipantTaskSnapshot.read(from: file)?.items.first { $0.id == assignment.id }
    }

    private func participantTaskCache(enrollment: UUID, scope: DeliveryScope, root: URL) throws -> URL {
        try HealthDataStorage.directory(for: scope, root: root)
            .appending(path: "tasks-\(enrollment.uuidString.lowercased()).json")
    }

    func participantBundleCache(
        for session: KeycloakSessionSnapshot, loadArchive: @escaping StudyBundleStore.ArchiveLoader
    ) throws -> StudyBundleStore {
        try participantBundleStore(root: participantApplicationSupport(), scope: participantDeliveryScope(for: session), loadArchive: loadArchive)
    }

    private func participantBundleStore(
        root: URL, scope: DeliveryScope, loadArchive: @escaping StudyBundleStore.ArchiveLoader
    ) throws -> StudyBundleStore {
        let directory = try HealthDataStorage.directory(for: scope, root: root)
        return StudyBundleStore(
            root: directory.appending(path: "StudyBundles", directoryHint: .isDirectory),
            deployment: Config.apiBaseURL,
            loadArchive: loadArchive
        )
    }
}
