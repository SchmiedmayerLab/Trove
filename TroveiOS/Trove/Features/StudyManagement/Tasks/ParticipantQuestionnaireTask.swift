//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveQuestionnaire
import GroveQuestionnaireFHIR
import ModelsR4
import SwiftUI
import TroveAPIClient
import TroveParticipant
import TroveParticipantUI


struct ParticipantQuestionnaireTask: View {
    private struct Preparation {
        let languages: [String]
        let retainedSession: OfflineTaskSession?
    }

    private struct Presentation: Identifiable {
        let instrument: ParticipantTaskRuntime.Instrument
        let questionnaire: GroveQuestionnaire.Questionnaire
        let account: KeycloakSessionSnapshot
        let assignmentVersion: Int64

        var id: UUID { instrument.session.id }
        var language: String { instrument.session.language.rawValue }
    }

    private enum TaskError: Error {
        case invalidSubject
    }

    let assignment: Components.Schemas.ParticipantTaskOccurrence
    let study: UUID

    @Environment(TroveAPIModule.self) private var api
    @Environment(ConsentModel.self) private var consent
    @State private var preparation: Preparation?
    @State private var selection: String?
    @State private var presentation: Presentation?
    @State private var current: Components.Schemas.ParticipantTaskOccurrence?
    @State private var outcome: TaskOutcomeStatus?
    @State private var awaitsConsent = false
    @State private var statusRead: UUID?
    @State private var statusLoaded = false
    @State private var statusFailed = false
    @State private var preparationFailed = false
    @State private var busy = false
    @State private var confirmFailure = false

    var body: some View {
        ParticipantTaskForm(
            status: formStatus, selectedLanguage: $selection, confirmFailure: $confirmFailure, isBusy: busy, onAction: act
        )
        .task(id: api.sessionSnapshot) { await reloadStatus() }
        .task(id: current?.version) { await prepare() }
        .task(id: awaitsConsent) {
            if awaitsConsent { catchingTask { await sendPendingConsent() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .participantTasksDidChange)) { _ in
            catchingTask { await reloadStatus() }
        }
        .sheet(item: $presentation) { active in
            if isCurrent(active) {
                ParticipantQuestionnaireSheet(active.questionnaire, language: active.language) { answers in
                    if let answers {
                        try await complete(answers, active: active, locale: Locale(identifier: active.language))
                    }
                    presentation = nil
                }
            }
        }
    }

    private var formStatus: ParticipantTaskForm.Status {
        let recorded = current?.state == .completed || current?.state == .failed
        switch outcome {
        case .pending:
            if recorded {
                return .pending(.outcomeRecorded)
            }
            return .pending(current?.state == .assigned ? .uploadAvailable : .closed)
        case .accepted:
            return .accepted
        case .rejected:
            return .rejected
        case .notSent:
            return .pending(.notSent)
        case .unconfirmed:
            return .pending(.unconfirmed)
        case nil:
            break
        }
        if recorded {
            return .outcomeRecorded
        }
        if statusFailed {
            return .unavailable
        }
        if statusLoaded && current?.state != .assigned {
            return .closed
        }
        if awaitsConsent {
            return .awaitingConsent
        }
        if let preparation, let current {
            return .ready(
                languages: preparation.languages,
                retainedLanguage: preparation.retainedSession?.language.rawValue,
                isOpen: isOpen(preparation.retainedSession?.assignment ?? current, at: Date())
            )
        }
        return preparationFailed ? .unavailable : .loading
    }

    private func act(_ action: ParticipantTaskForm.Action) {
        switch action {
        case .retry:
            if awaitsConsent {
                catchingTask { await sendPendingConsent(again: true) }
            } else if statusFailed {
                catchingTask { await reloadStatus() }
            } else {
                catchingTask { await prepare() }
            }
        case .start:
            guard let preparation else {
                return
            }
            catchingTask {
                do {
                    try await open(preparation)
                } catch DeliveryJournalError.consentPending {
                    await reloadStatus()
                }
            }
        case .upload:
            guard case .pending(let command) = outcome else {
                return
            }
            catchingTask {
                guard let account = api.sessionSnapshot else {
                    return
                }
                await upload(command, for: account)
            }
        case .reportIncomplete:
            catchingTask { try await reportIncomplete() }
        }
    }

    private func isOpen(_ evidence: Components.Schemas.ParticipantTaskOccurrence, at time: Date) -> Bool {
        time >= evidence.opensAt && (evidence.cutoffAt.map { time < $0 } ?? true)
    }

    private func reloadStatus() async {
        guard let account = api.sessionSnapshot else {
            return
        }
        let read = UUID()
        statusRead = read
        do {
            let status = try await api.cachedParticipantTaskStatus(id: assignment.id, enrollmentID: assignment.enrollmentId, for: account)
            guard canApplyStatus(read, for: account) else {
                return
            }
            if status.assignment?.version != current?.version || status.assignment?.state != current?.state {
                preparation = nil
                preparationFailed = false
                presentation = nil
                confirmFailure = false
            }
            current = status.assignment
            outcome = status.outcome
            awaitsConsent = status.awaitsConsent
            statusLoaded = true
            statusFailed = false
            if outcome != nil || current?.state != .assigned {
                presentation = nil
                confirmFailure = false
            }
        } catch DeliveryJournalError.sourceRevoked {
            guard canApplyStatus(read, for: account) else {
                return
            }
            current = nil
            outcome = nil
            preparation = nil
            presentation = nil
            confirmFailure = false
            statusLoaded = true
            statusFailed = false
        } catch {
            guard canApplyStatus(read, for: account), !statusLoaded else {
                return
            }
            statusFailed = true
        }
    }

    private func sendPendingConsent(again: Bool = false) async {
        guard let enrollment = UUID(uuidString: assignment.enrollmentId) else {
            return
        }
        await consent.resume(enrollment: enrollment, again: again)
        await reloadStatus()
    }

    private func canApplyStatus(_ read: UUID, for account: KeycloakSessionSnapshot) -> Bool {
        !_Concurrency.Task.isCancelled && api.sessionSnapshot == account && statusRead == read
    }

    private func prepare() async {
        guard outcome == nil, let current, current.state == .assigned, let account = api.sessionSnapshot else {
            return
        }
        preparationFailed = false
        do {
            let pinned = try await api.prepareParticipantTask(current, study: study, for: account)
            let questionnaire = try form(from: pinned.questionnaire)
            let evidence = pinned.retainedSession?.assignment ?? current
            let languages = evidence.administrationLanguages.filter {
                questionnaire.renderingLanguage(for: Locale(identifier: $0)) == $0
            }
            guard canOpen(version: current.version, for: account) else {
                return
            }
            selection = languages.count == 1 ? languages.first : nil
            preparation = Preparation(languages: languages, retainedSession: pinned.retainedSession)
        } catch {
            guard canOpen(version: current.version, for: account) else {
                return
            }
            preparationFailed = true
        }
    }

    private func canOpen(version: Int64, for account: KeycloakSessionSnapshot) -> Bool {
        !_Concurrency.Task.isCancelled && api.sessionSnapshot == account && current?.version == version
            && current?.state == .assigned && outcome == nil
    }

    private func isCurrent(_ active: Presentation) -> Bool {
        canOpen(version: active.assignmentVersion, for: active.account)
    }

    private func open(_ prepared: Preparation) async throws {
        guard !busy, let account = api.sessionSnapshot, let current, canOpen(version: current.version, for: account) else {
            return
        }
        let tag = prepared.retainedSession?.language.rawValue ?? selection
        guard let tag, prepared.languages.contains(tag), let language = LanguageTag(rawValue: tag) else {
            throw TroveAPIModule.ParticipantTasksError.unavailableLanguage
        }
        busy = true
        defer { busy = false }
        let instrument = try await api.openParticipantTask(current, study: study, language: language, for: account)
        let questionnaire = try form(from: instrument.questionnaire)
        let retained = instrument.session.language.rawValue
        guard questionnaire.renderingLanguage(for: Locale(identifier: retained)) == retained else {
            throw TroveAPIModule.ParticipantTasksError.unavailableLanguage
        }
        guard canOpen(version: current.version, for: account) else {
            return
        }
        preparation = Preparation(languages: [retained], retainedSession: instrument.session)
        presentation = Presentation(instrument: instrument, questionnaire: questionnaire, account: account, assignmentVersion: current.version)
    }

    private func form(from bytes: Data) throws -> GroveQuestionnaire.Questionnaire {
        let resource = try JSONDecoder().decode(ModelsR4.Questionnaire.self, from: bytes)
        return try GroveQuestionnaire.Questionnaire(resource, clock: .live(in: .current))
    }
}


extension ParticipantQuestionnaireTask {
    private func complete(_ answers: QuestionnaireResponses, active: Presentation, locale: Locale) async throws {
        let session = active.instrument.session
        let authored = Date()
        guard isCurrent(active), authored >= session.startedAt, isOpen(session.assignment, at: authored) else {
            throw TroveAPIModule.ParticipantTasksError.assignmentClosed
        }
        guard let enrollment = UUID(uuidString: session.assignment.enrollmentId),
              let system = URL(string: "urn:trove:study:\(study.uuidString.lowercased()):participants") else {
            throw TaskError.invalidSubject
        }
        let identifier = ModelsR4.Identifier(
            system: FHIRPrimitive(FHIRURI(system)),
            value: FHIRPrimitive(FHIRString(enrollment.uuidString.lowercased()))
        )
        let response = try ParticipantQuestionnaireResponse.build(
            from: answers,
            publishedQuestionnaire: active.instrument.questionnaire,
            subject: Reference(identifier: identifier, type: "Patient"),
            renderedIn: locale,
            authored: (authored, .current)
        )
        let payload = TaskOutcomeCommand.Payload.completion(response: try JSONEncoder().encode(response))
        let command = try await stage(payload, for: active.instrument, account: active.account)
        catchingTask { await upload(command, for: active.account) }
    }

    private func reportIncomplete() async throws {
        guard !busy, let account = api.sessionSnapshot, let current, canOpen(version: current.version, for: account),
              let retained = preparation?.retainedSession else {
            return
        }
        busy = true
        defer { busy = false }
        let active = try await api.openParticipantTask(current, study: study, language: retained.language, for: account)
        let failedAt = Date()
        guard failedAt >= active.session.startedAt, isOpen(active.session.assignment, at: failedAt) else {
            throw TroveAPIModule.ParticipantTasksError.assignmentClosed
        }
        let command = try await stage(.failure(failedAt: failedAt), for: active, account: account)
        catchingTask { await upload(command, for: account) }
    }

    private func stage(
        _ payload: TaskOutcomeCommand.Payload, for instrument: ParticipantTaskRuntime.Instrument, account: KeycloakSessionSnapshot
    ) async throws -> TaskOutcomeCommand {
        let command = try await api.stageParticipantOutcome(payload, for: instrument, command: UUID(), session: account)
        if api.sessionSnapshot == account {
            statusRead = nil
            outcome = .pending(command)
        }
        return command
    }

    private func upload(_ command: TaskOutcomeCommand, for account: KeycloakSessionSnapshot) async {
        guard !busy else {
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await api.sendParticipantOutcome(command, study: study, for: account)
            await reloadStatus()
        } catch TroveAPIModule.ParticipantTasksError.assignmentClosed, DeliveryJournalError.sourceRevoked {
            await reloadStatus()
        } catch {
            // The exact bytes remain queued. A later upload uses the original command.
            guard !_Concurrency.Task.isCancelled, api.sessionSnapshot == account else {
                return
            }
            ErrorHandler.shared.handle(error)
        }
    }
}
