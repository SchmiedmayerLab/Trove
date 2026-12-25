// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import TroveAPIServer


struct StudyExportBrowserForm: ServerMiddleware {
    static let operations = [Operations.RedeemStudyExportBrowserDownload.id, Operations.CancelStudyExportBrowserDownload.id]
    static let controlOperations = [
        Operations.CreateStudyExportBrowserDownload.id, Operations.GetStudyExportBrowserDownload.id,
        Operations.ReleaseStudyExportBrowserDownload.id, Operations.CloseStudyExportBrowserDownloadSession.id
    ]

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard Self.operations.contains(operationID) || operationID == Operations.CreateStudyExportBrowserDownload.id else {
            return try await next(request, body, metadata)
        }
        guard let body else { throw ServerError.invalidRequestBody }
        let bytes: Data
        do {
            bytes = try await BoundedRequestBody.collect(body, upTo: 512)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ServerError.invalidRequestBody
        }
        var response = try await next(request, HTTPBody(bytes), metadata)
        if operationID == Operations.RedeemStudyExportBrowserDownload.id, response.0.status == .ok {
            // OpenAPI URI-encodes typed header values. The native download manager
            // needs the actual Content-Disposition syntax and exact stream length.
            guard let disposition = response.0.headerFields[.contentDisposition]?.removingPercentEncoding,
                  let archive = response.1, case .known(let count) = archive.length else {
                throw ServerError.unexpectedError
            }
            response.0.headerFields[.contentDisposition] = disposition
            response.0.headerFields[.contentLength] = String(count)
        }
        return response
    }
}


extension Controller {
    func createStudyExportBrowserDownload(
        _ input: Operations.CreateStudyExportBrowserDownload.Input
    ) async throws -> Operations.CreateStudyExportBrowserDownload.Output {
        guard case .json(let body) = input.body else { throw ServerError.jsonBodyRequired }
        let target = try StudyExportBrowserDownloads.Target(study: input.path.studyId.requireId(), export: input.path.exportId.requireId())
        let archive = try StudyExportBrowserDownloads.Archive(bytes: body.byteCount, sha256: body.sha256)
        let grant = try await inBrowserSession { session in
            try await browserDownloads.verifySession(session)
            let descriptor = try await studyService.withStudyExport(
                studyID: target.study, id: target.export, part: nil, readCommitted: true
            ) { job in
                let descriptor = try await job.archiveDescriptor()
                guard descriptor.byteCount == UInt64(archive.bytes), descriptor.contentSHA256 == archive.sha256 else {
                    throw ServerError.conflict("The archive does not match the requested capture")
                }
                return descriptor
            }
            try await browserDownloads.verifySession(session)
            return try await browserDownloads.mint(target: target, session: session, descriptor: descriptor)
        }
        return .ok(.init(body: .json(.init(downloadId: grant.id.uuidString, capability: grant.capability))))
    }

    func redeemStudyExportBrowserDownload(
        _ input: Operations.RedeemStudyExportBrowserDownload.Input
    ) async throws -> Operations.RedeemStudyExportBrowserDownload.Output {
        guard case .urlEncodedForm(let body) = input.body else { throw ServerError.invalidRequestBody }
        let target = try StudyExportBrowserDownloads.Target(study: input.path.studyId.requireId(), export: input.path.exportId.requireId())
        let redemption = try await browserDownloads.redeem(target: target, capability: body.capability)
        do {
            let actor = try await browserActor(redemption)
            let descriptor = redemption.descriptor
            let download = try await AuthContext.$current.withValue(actor) {
                try await studyService.openArchiveDownload(studyID: target.study, id: target.export, expectedDescriptor: descriptor) {
                    try await browserDownloads.verifySession(redemption.session)
                }
            }
            try await browserDownloads.checkStreaming(redemption.id)
            let archive = StudyExportBrowserBody(
                source: download.body,
                descriptor: descriptor,
                downloads: browserDownloads,
                id: redemption.id,
                authorizeTail: download.authorizeSegment
            )
            return .ok(.init(headers: .init(
                cacheControl: .noStore,
                contentDisposition: "attachment; filename=\"study-export-\(target.export.uuidString.lowercased()).tar\""
            ), body: .binary(archive.body)))
        } catch {
            await browserDownloads.fail(redemption.id)
            throw error
        }
    }

    func getStudyExportBrowserDownload(
        _ input: Operations.GetStudyExportBrowserDownload.Input
    ) async throws -> Operations.GetStudyExportBrowserDownload.Output {
        let target = try StudyExportBrowserDownloads.Target(study: input.path.studyId.requireId(), export: input.path.exportId.requireId())
        let id = try input.path.downloadId.requireId()
        let progress = try await inBrowserSession { session in
            try await studyService.checkExportAccess(studyID: target.study)
            try await browserDownloads.verifySession(session)
            return try await browserDownloads.progress(target: target, id: id, session: session)
        }
        let visible = progress.state == .cancelled ? "failed" : progress.state.rawValue
        guard let state = Components.Schemas.StudyExportBrowserProgress.StatePayload(rawValue: visible) else {
            throw ServerError.unexpectedError
        }
        return .ok(.init(body: .json(.init(state: state, bytesSent: String(progress.bytesSent)))))
    }

    func releaseStudyExportBrowserDownload(
        _ input: Operations.ReleaseStudyExportBrowserDownload.Input
    ) async throws -> Operations.ReleaseStudyExportBrowserDownload.Output {
        let target = try StudyExportBrowserDownloads.Target(study: input.path.studyId.requireId(), export: input.path.exportId.requireId())
        let id = try input.path.downloadId.requireId()
        try await inBrowserSession { try await release(target, id: id, session: $0) }
        return .noContent(.init())
    }

    private func release(
        _ target: StudyExportBrowserDownloads.Target, id: UUID, session: StudyExportBrowserDownloads.Session
    ) async throws {
        let expected = try await browserDownloads.pendingRelease(target: target, id: id, session: session)
        do {
            try await studyService.withStudyExport(
                studyID: target.study,
                id: target.export,
                part: "browser-download-release",
                commit: { job in
                    try await browserDownloads.verifySession(session)
                    try await browserDownloads.acceptRelease(target: target, id: id, session: session, on: job.sql)
                }
            ) { job in
                guard try await job.archiveDescriptor() == expected else { throw ServerError.forbidden }
            }
        } catch where ServerError.isTemporary(error) {
            // Nothing was decided. The browser repeats the release, and each repetition is authorized completely. The transfer
            // keeps its time, because another release of it can still be running.
            throw error
        } catch {
            await browserDownloads.fail(id)
            throw error
        }
    }

    func closeStudyExportBrowserDownloadSession(
        _ input: Operations.CloseStudyExportBrowserDownloadSession.Input
    ) async throws -> Operations.CloseStudyExportBrowserDownloadSession.Output {
        try await browserDownloads.closeSession(AuthContext.requireCurrent())
        return .noContent(.init())
    }

    func cancelStudyExportBrowserDownload(
        _ input: Operations.CancelStudyExportBrowserDownload.Input
    ) async throws -> Operations.CancelStudyExportBrowserDownload.Output {
        guard case .urlEncodedForm(let body) = input.body else { throw ServerError.invalidRequestBody }
        let target = try StudyExportBrowserDownloads.Target(study: input.path.studyId.requireId(), export: input.path.exportId.requireId())
        try await browserDownloads.cancel(target: target, capability: body.capability)
        return .noContent(.init())
    }

    /// A request needs a valid token when it starts. From then on the live session and the live access decide, so a long check does
    /// not fail because its token expires meanwhile.
    private func inBrowserSession<Value: Sendable>(
        _ operation: (StudyExportBrowserDownloads.Session) async throws -> Value
    ) async throws -> Value {
        let actor = try AuthContext.checkIsResearcher()
        let session = try StudyExportBrowserDownloads.Session(actor)
        return try await AuthContext.$current.withValue(actor.authorizedBySession()) { try await operation(session) }
    }

    private func browserActor(_ redemption: StudyExportBrowserDownloads.Redemption) async throws -> AuthContext {
        try await browserDownloads.verifySession(redemption.session)
        guard let identity = browserDownloads.configuration.identity else { throw ServerError.forbidden }
        return try await identity.resolve(
            requester: redemption.session.actor,
            clientID: redemption.session.client,
            using: studyService.authorizationService.grantorAuthority,
            sessionID: redemption.session.id
        )
    }
}
