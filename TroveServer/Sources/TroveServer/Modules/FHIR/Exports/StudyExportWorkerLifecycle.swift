// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Vapor


actor StudyExportWorkerLoop {
    struct Identity: Sendable {
        let researcherRole: String
        let participantRole: String
        let clientPolicy: KeycloakClientPolicy
        let auditConfiguration: AuditConfiguration

        func resolve(_ candidate: StudyExportDispatch.Candidate, using authority: GrantorAuthorityProvider) async throws -> AuthContext {
            try await resolve(requester: candidate.requester, clientID: candidate.clientID, using: authority)
        }

        func resolve(
            requester: AuditActor,
            clientID: String?,
            using authority: GrantorAuthorityProvider,
            tokenExpiry: Date? = nil,
            sessionID: String? = nil
        ) async throws -> AuthContext {
            guard let clientID, (try? clientPolicy.access(for: clientID)) == .interactive else { throw ServerError.forbidden }
            let current = try await authority.fetch(requester)
            guard current.enabled, current.issuer.utf8.elementsEqual(requester.issuer.utf8),
                  current.subject.utf8.elementsEqual(requester.subject.utf8),
                  current.roles.contains(researcherRole) else { throw ServerError.forbidden }
            return AuthContext(
                issuer: current.issuer,
                subject: current.subject,
                email: "",
                roles: current.roles,
                groups: current.groups,
                researcherRole: researcherRole,
                participantRole: participantRole,
                auditConfiguration: auditConfiguration,
                executingClientID: clientID,
                tokenExpiresAt: tokenExpiry,
                sessionID: sessionID
            )
        }
    }

    private let studies: StudyService
    private let identity: Identity
    private var task: Task<Void, Never>?
    private var nextBrowserCleanup = ContinuousClock.now

    init(studies: StudyService, identity: Identity) {
        self.studies = studies
        self.identity = identity
    }

    func start(logger: Logger) {
        guard task == nil else {
            return
        }
        task = Task {
            while !Task.isCancelled {
                do {
                    if ContinuousClock.now >= nextBrowserCleanup {
                        nextBrowserCleanup = ContinuousClock.now.advanced(by: .seconds(60))
                        guard let sql = studies.repository.database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
                        try await StudyExportBrowserDownloads.reap(on: sql)
                    }
                    try await tick()
                } catch is CancellationError {
                    break
                } catch where ServerError.isClockDeferral(error) {
                    logger.notice("Study export preparation step deferred")
                } catch {
                    logger.error("Study export preparation step failed")
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
        task = nil
    }

    /// Each attempt confirms the stored requester's current authority and obtains the database lease.
    func tick() async throws {
        guard let sql = studies.repository.database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let dispatch = StudyExportDispatch(sql: sql)
        guard let candidate = try await dispatch.next() else {
            return
        }
        if let abandoned = candidate.abandoned {
            // The worker of this attempt stopped before it could record a failure. Without this, an export that stops its
            // process every time would start again as soon as its lease expires.
            try await StudyExportDispatch.recordFailure(candidate, denied: false, on: studies.repository.database, of: abandoned)
            return
        }
        do {
            let actor = try await identity.resolve(candidate, using: studies.authorizationService.grantorAuthority)
            try Task.checkCancellation()
            try await AuthContext.$current.withValue(actor) {
                _ = try await studies.executeStudyExport(
                    studyID: candidate.studyID, id: candidate.jobID, dispatch: candidate
                )
            }
        } catch {
            try Task.checkCancellation()
            let denied = StudyExportDispatch.isDenial(error)
            // An attempt that had started recorded its failure and changed the request, so this applies only to one that had not.
            try await StudyExportDispatch.recordFailure(candidate, denied: denied, on: studies.repository.database)
            if !denied {
                throw error
            }
        }
    }
}


struct StudyExportWorkerLifecycle: LifecycleHandler {
    /// Starts export work only after Vapor parses the serve command and starts listening.
    struct Serve: AsyncCommand {
        let serve: ServeCommand
        let loop: StudyExportWorkerLoop

        var help: String { serve.help }
        var signature: ServeCommand.Signature { serve.signature }

        func run(using context: CommandContext, signature: ServeCommand.Signature) async throws {
            try await serve.run(using: context, signature: signature)
            await loop.start(logger: context.application.logger)
        }
    }

    let loop: StudyExportWorkerLoop

    func shutdownAsync(_ application: Application) async {
        await loop.stop()
    }
}
