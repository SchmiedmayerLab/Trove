// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import OpenAPIRuntime
import TroveAPIServer


extension Controller {
    func createStudyExport(_ input: Operations.CreateStudyExport.Input) async throws -> Operations.CreateStudyExport.Output {
        guard case .json(let request) = input.body else { throw ServerError.jsonBodyRequired }
        let job = try await studyService.createStudyExport(studyID: input.path.studyId.requireId(), input: request)
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(job)))
    }

    func getStudyExport(_ input: Operations.GetStudyExport.Input) async throws -> Operations.GetStudyExport.Output {
        let job = try await studyService.studyExportManifest(
            studyID: input.path.studyId.requireId(), id: input.path.exportId.requireId()
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(job)))
    }

    func executeStudyExport(_ input: Operations.ExecuteStudyExport.Input) async throws -> Operations.ExecuteStudyExport.Output {
        let studyID = try input.path.studyId.requireId()
        let jobID = try input.path.exportId.requireId()
        let job = if input.query.background != false {
            try await studyService.queueStudyExport(studyID: studyID, id: jobID)
        } else {
            try await studyService.executeStudyExport(studyID: studyID, id: jobID)
        }
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(job)))
    }

    func getStudyExportPage(_ input: Operations.GetStudyExportPage.Input) async throws -> Operations.GetStudyExportPage.Output {
        let (offset, limit) = (input.query.offset ?? 0, input.query.limit ?? 20)
        do {
            let page = try await studyService.withStudyExport(
                studyID: input.path.studyId.requireId(), id: input.path.exportId.requireId(), part: "records:\(offset):\(limit)"
            ) {
                try await $0.page(offset: offset, limit: limit)
            }
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(page)))
        } catch AuthorizedExport.PageFailure.memberExceedsBudget {
            return .default(statusCode: 503, .init(body: .applicationProblemJson(.init(
                title: "Study Export Index Capacity Exceeded",
                status: 503,
                detail: "The next index member exceeds the response limit. Download the export archive for its contents."
            ))))
        }
    }

    func downloadStudyExport(_ input: Operations.DownloadStudyExport.Input) async throws -> Operations.DownloadStudyExport.Output {
        let study = try input.path.studyId.requireId()
        let id = try input.path.exportId.requireId()
        let body = if try AuthContext.checkIsResearcher().sessionID == nil {
            try await studyService.openArchiveDownload(studyID: study, id: id).body
        } else {
            try await inLiveSession { session in
                try await browserDownloads.verifySession(session)
                return try await studyService.openArchiveDownload(studyID: study, id: id) {
                    try await browserDownloads.verifySession(session)
                }.body
            }
        }
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .binary(body)))
    }
}
