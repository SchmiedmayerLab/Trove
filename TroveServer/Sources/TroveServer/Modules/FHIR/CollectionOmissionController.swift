//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import TroveAPIServer


extension Controller {
    func submitParticipantOmissions(
        _ input: Operations.SubmitParticipantOmissions.Input
    ) async throws -> Operations.SubmitParticipantOmissions.Output {
        _ = try AuthContext.checkIsParticipant()
        guard case .json(let body) = input.body else { throw ServerError.invalidRequestBody }
        let results = try await clinicalEventService.acceptOmissions(
            body.omissions,
            sourceID: input.path.sourceId.requireId(),
            installation: .init(registrationID: input.headers.troveSourceInstallationID, credentialBase64: input.headers.troveSourceCredential)
        )
        return .ok(.init(body: .json(results)))
    }

    func getStudyOmissions(_ input: Operations.GetStudyOmissions.Input) async throws -> Operations.GetStudyOmissions.Output {
        let limit = input.query.limit ?? 50
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Request between 1 and 100 omissions") }
        let page = try await studyService.omissionPage(
            studyID: input.path.studyId.requireId(), before: input.query.before, limit: limit
        )
        return .ok(.init(headers: .init(cacheControl: .noStore), body: .json(page)))
    }
}


extension CollectionOmissionEntry {
    init(_ submission: Components.Schemas.CollectionOmission) throws {
        let record = submission.record
        try self.init(
            omissionID: submission.omissionId.requireId(),
            kind: record.kind == .recordRefused ? .recordRefused : .fieldsOmitted,
            profile: record.profile,
            sourceTypeIdentifier: record.sourceTypeIdentifier,
            recordSystem: record.sourceRecord.system,
            recordValue: record.sourceRecord.value,
            effectiveStart: record.effectiveStart,
            effectiveEnd: record.effectiveEnd,
            reasons: record.reasons.map { .init(code: $0.code, location: $0.location) },
            consentIDs: submission.consentIds.map { try $0.requireId() }
        )
    }
}


extension ClinicalEventService {
    /// Members commit independently in input order, each in its own source-owner transaction.
    func acceptOmissions(
        _ submissions: [Components.Schemas.CollectionOmission], sourceID: UUID, installation: SourceInstallationProof
    ) async throws -> [Components.Schemas.CollectionOmissionResult] {
        let context = try AuthContext.checkIsParticipant()
        guard (1...128).contains(submissions.count) else { throw ServerError.badRequest("Submit between 1 and 128 omissions") }
        let source = try await SourceBindingService(database: database).find(id: sourceID)
        _ = try await installation.validate(source: source, on: database)
        var results: [Components.Schemas.CollectionOmissionResult] = []
        for submission in submissions {
            try Task.checkCancellation()
            do {
                let entry = try CollectionOmissionEntry(submission)
                let outcome = try await CollectionOmissionStore.admissionTransaction(on: database) { transaction in
                    let owned = try await ClinicalEventStore(database: transaction)
                        .lockSourceOwner(sourceID: sourceID, context: context, on: transaction)
                    _ = try await installation.validate(source: owned, on: transaction)
                    return try await CollectionOmissionStore(
                        database: transaction, source: owned, auditContext: context.auditContext, providerConnection: nil
                    )
                    .retain(entry)
                }
                switch outcome {
                case .retained(let receipt):
                    results.append(.retained(.init(
                        omissionId: receipt.omissionID.uuidString.lowercased(),
                        sourceId: receipt.sourceID.uuidString.lowercased(),
                        receivedAt: receipt.receivedAt,
                        retainedConsentIds: receipt.retainedConsentIDs.map { $0.uuidString.lowercased() }.sorted(),
                        closedConsentIds: receipt.closedConsentIDs.map { $0.uuidString.lowercased() }.sorted()
                    )))
                case .allTargetsClosed:
                    results.append(.refused(.init(
                        title: "Data Collection Closed",
                        status: 410,
                        detail: "The study has closed data collection",
                        omissionClosure: submission.closureBinding(sourceID: sourceID)
                    )))
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                results.append(.refused(omissionRefusal(error)))
            }
        }
        return results
    }

    private func omissionRefusal(_ error: any Error) -> Components.Schemas.ProblemDetails {
        let constraint = (error as? any DatabaseError)?.isConstraintFailure == true
        let refusal = error as? ServerError ?? .busy(for: error)
        let status = refusal?.status.code ?? (constraint ? 409 : 500)
        if ServerError.isClockDeferral(error) || ServerError.isLockTimeout(error) {
            database.logger.notice("Omission member deferred", metadata: ["errorType": .string(String(reflecting: type(of: error)))])
        } else if status >= 500 {
            database.logger.error("Omission member failed", metadata: ["errorType": .string(String(reflecting: type(of: error)))])
        }
        let problem = Components.Schemas.ProblemDetails(title: "Omission Rejected", status: status, detail: refusal?.detail)
        if problem.reportsInactiveInstallation {
            return problem
        }
        return .init(
            title: status >= 500 ? "Omission Unavailable" : "Omission Rejected",
            status: status,
            detail: status >= 500 ? "Retry the unchanged omission" : "The omission could not be retained",
            retryAfter: refusal?.clockWait
        )
    }
}
