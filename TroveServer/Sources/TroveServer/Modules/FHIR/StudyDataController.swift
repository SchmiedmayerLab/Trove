//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveFHIRContract
import TroveAPIServer


extension Controller {
    private static func observationFilter(_ query: Operations.GetStudyData.Input.Query) throws -> StudyDataQuery.ObservationFilter? {
        var filter = StudyDataQuery.ObservationFilter()
        if let source = query.sourceRepository {
            guard let repository = SourceRepositoryKind(rawValue: source.rawValue) else {
                throw ServerError.badRequest("Unknown study Observation source repository")
            }
            filter.repository = repository
        }
        if query.codeSystem != nil || query.code != nil {
            guard let system = query.codeSystem, let code = query.code,
                  (1...512).contains(system.utf8.count), (1...512).contains(code.utf8.count), !code.utf8.contains(0),
                  (try? IdentifierSystem(system)) != nil else {
                throw ServerError.badRequest("Supply an absolute code system and a nonempty code together")
            }
            filter.coding = .init(system: system, code: code)
        }
        return query.observationsOnly == true || filter.repository != nil || filter.coding != nil ? filter : nil
    }

    func getStudyData(_ input: Operations.GetStudyData.Input) async throws -> Operations.GetStudyData.Output {
        do {
            let page = try await studyService.dataPage(
                studyID: input.path.studyId.requireId(),
                versions: input.query.versions == .history ? .history : .current,
                before: input.query.before.map { try $0.requireId() },
                limit: input.query.limit ?? 20,
                filter: try Self.observationFilter(input.query)
            )
            return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(page)))
        } catch StudyProjectionJSON.Failure.outputTooLarge {
            // Only this closed, payload-free failure produces actionable capacity detail.
            // Other server failures continue through the ordinary sanitized error middleware.
            return .default(statusCode: 503, .init(body: .applicationProblemJson(.init(
                title: "Study Data Capacity Exceeded",
                status: 503,
                detail: "Study data exceeds the response limit; request fewer outputs"
            ))))
        }
    }
}
