// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import JWTKit
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension AuthoringJobTests {
    private actor Calls {
        private(set) var count = 0

        func record() {
            count += 1
        }
    }

    /// The parts of a job response these tests compare.
    private struct JobSummary: Decodable {
        struct Candidate: Decodable {
            let questionnaireDigest: String
            let validation: String
        }

        let id: String
        let status: String
        let baseRevision: String
        let appliedRevision: String?
        let candidate: Candidate?
        let reviewSHA256: String?
    }

    /// Authenticated requests to one study.
    private struct StudyRequests {
        let app: Application
        let token: String
        let study: UUID
        var delegationID: UUID?

        var base: String {
            "\(apiBasePath)/studies/\(study)"
        }

        func send(
            _ method: HTTPMethod,
            _ path: String,
            revision: UUID? = nil,
            review: (id: UUID, sha256: String)? = nil,
            body: (any Encodable & Sendable)? = nil
        ) async throws -> (HTTPStatus, Data) {
            var result: (HTTPStatus, Data) = (.internalServerError, Data())
            try await app.test(method, base + path, beforeRequest: { request in
                request.bearerAuth(token)
                if let delegationID {
                    request.headers.replaceOrAdd(name: "Trove-Delegation-ID", value: delegationID.uuidString)
                }
                if let revision {
                    request.headers.replaceOrAdd(name: "If-Match", value: "\"\(revision.uuidString)\"")
                }
                if let review {
                    request.headers.replaceOrAdd(name: "Trove-Authoring-Job-ID", value: review.id.uuidString)
                    request.headers.replaceOrAdd(name: "Trove-Authoring-Review-SHA256", value: review.sha256)
                }
                if let body {
                    try request.encodeJSONBody(body)
                }
            }) { response in
                result = (response.status, Data(buffer: response.body))
            }
            return result
        }

        /// Posts to a job route and decodes the job it returns.
        func job(_ path: String, body: (any Encodable & Sendable)? = nil, revision: UUID? = nil) async throws -> JobSummary {
            let (status, data) = try await send(.POST, path, revision: revision, body: body)
            #expect(status == .ok)
            return try JSONDecoder().decode(JobSummary.self, from: data)
        }
    }

    private static var validator: FHIRValidationClient {
        FHIRValidationClient(expectedIdentity: QuestionnaireWorkerReply.identity, sendForPurpose: { purpose, bytes in
            (200, try QuestionnaireWorkerReply.body(for: bytes, purpose: purpose))
        })
    }

    private static let placeholder = ComponentData.questionnaire(.init(questionnaire: "{}"))

    private static func auditActions(_ app: Application) async throws -> [String] {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT action FROM audit_events ORDER BY action").all()
        return try rows.map { try $0.decode(column: "action", as: String.self) }
    }

    private static func source(document name: String) throws -> Components.Schemas.AuthoringSourceInput {
        let document = try Data(contentsOf: fixtures.appending(path: "\(name).docx"))
        return .init(requestId: UUID().uuidString, format: .docx, sourceBase64: document.base64EncodedString())
    }

    /// Creates the questionnaire component the weekly proposal targets, with placeholder content.
    private static func target(_ proposal: Components.Schemas.AuthoringCandidateInput, study: Study, in app: Application) async throws -> UUID {
        let component = Component(studyId: try study.requireId(), data: placeholder, name: "Target", id: try proposal.componentId.requireId())
        try await component.create(on: app.db)
        return try component.requireId()
    }

    @discardableResult
    private static func apply(
        _ proposal: Components.Schemas.AuthoringCandidateInput, review: (UUID, String), study: Study, in app: Application
    ) async throws -> ComponentService.QuestionnaireComponent {
        try await app.grove[ComponentService.self].replaceQuestionnaire(
            studyID: study.requireId(),
            id: proposal.componentId.requireId(),
            expectedRevision: study.draftRevision,
            name: proposal.instrument.name,
            content: proposal.instrument.data,
            administrationLanguages: proposal.instrument.administrationLanguages,
            authoringReview: review
        )
    }

    /// Creates and extracts a job for the named Word fixture at the study's current revision.
    private static func extractedJob(_ name: String, study: Study, in app: Application) async throws -> UUID {
        let service = app.grove[StudyService.self]
        let job = try await service.createAuthoringJob(studyID: study.requireId(), revision: study.draftRevision, input: source(document: name))
        let id = try job.id.requireId()
        _ = try await service.extractAuthoringJob(studyID: study.requireId(), id: id)
        return id
    }

    private static func verifyHTTPApply(
        _ proposal: Components.Schemas.AuthoringCandidateInput, review: (id: UUID, sha256: String), study: Study, requests: StudyRequests
    ) async throws -> (data: ComponentData, applied: UUID?) {
        let path = "/components/questionnaire/\(proposal.componentId)"
        let (applied, body) = try await requests.send(.PUT, path, revision: study.draftRevision, review: review, body: proposal.instrument)
        try #require(applied == .ok)
        let response = try JSONDecoder().decode(Components.Schemas.QuestionnaireComponentResponse.self, from: body)
        let (replayed, _) = try await requests.send(.PUT, path, revision: study.draftRevision, review: review, body: proposal.instrument)
        #expect(replayed == .preconditionFailed)
        let current = try #require(try await Study.find(study.requireId(), on: requests.app.db))
        #expect(response.draftRevision == current.draftRevision.uuidString)
        return (.questionnaire(proposal.instrument.data), current.draftRevision)
    }

    /// Another edit advances the draft after the review. Neither revision applies the candidate, and the job
    /// accepts no new review.
    private static func verifyStaleApply(
        _ proposal: Components.Schemas.AuthoringCandidateInput, review: (id: UUID, sha256: String), study: Study, requests: StudyRequests
    ) async throws -> (data: ComponentData, applied: UUID?) {
        let path = "/components/questionnaire/\(proposal.componentId)"
        let edit = Components.Schemas.QuestionnaireComponentInput(name: "Edited elsewhere", data: proposal.instrument.data)
        let (edited, _) = try await requests.send(.PUT, path, revision: study.draftRevision, body: edit)
        #expect(edited == .ok)
        let current = try #require(try await Study.find(study.requireId(), on: requests.app.db))
        for revision in [study.draftRevision, current.draftRevision] {
            let (status, _) = try await requests.send(.PUT, path, revision: revision, review: review, body: proposal.instrument)
            #expect(status == .preconditionFailed)
        }
        let (renewed, _) = try await requests.send(.POST, "/authoring-jobs/\(review.id)/candidate", body: proposal)
        #expect(renewed == .preconditionFailed)
        #expect(try await Component.find(proposal.componentId.requireId(), on: requests.app.db)?.name == "Edited elsewhere")
        return (.questionnaire(proposal.instrument.data), nil)
    }

    // swiftlint:disable:next function_parameter_count
    private static func verifyDelegatedApply(
        _ status: HTTPStatus, revoked: Bool, reviewID: UUID, study: Study, proposal: Components.Schemas.AuthoringCandidateInput, in app: Application
    ) async throws {
        let after = try #require(try await Study.find(study.requireId(), on: app.db))
        let component = try #require(try await Component.find(proposal.componentId.requireId(), on: app.db))
        let appliedRevision = try #require(try await AuthoringJobRecord.find(reviewID, on: app.db)).appliedRevision
        if revoked {
            #expect(status == .forbidden)
            #expect(after.draftRevision == study.draftRevision)
            #expect(component.data == Self.placeholder)
            #expect(appliedRevision == nil)
            #expect(try await Self.auditActions(app).contains("authoring.job.applied") == false)
        } else {
            #expect(status == .ok)
            #expect(after.draftRevision != study.draftRevision)
            #expect(component.data == .questionnaire(proposal.instrument.data))
            #expect(appliedRevision == after.draftRevision)
            try await Self.checkApplyAudit(id: reviewID, revision: after.draftRevision, in: app)
        }
    }

    @Test
    func workerResponsesMapToExtractionResults() async throws {
        let worker = try await TestApp.makeApplication()
        let socket = NSTemporaryDirectory() + "trove-authoring-\(UUID().uuidString.prefix(8)).sock"
        let instructions = try Data(contentsOf: Self.fixtures.appending(path: "instructions.passages.json"))
        worker.post("pdf") { _ in Response(status: .unprocessableEntity) }
        worker.post("docx") { _ in
            let headers: HTTPHeaders = ["Content-Type": "application/json", "Trove-Extractor-Identity": DocumentExtraction.syntheticIdentity]
            return Response(status: .ok, headers: headers, body: .init(data: instructions))
        }
        worker.post("text") { _ in
            Response(status: .ok, headers: ["Content-Type": "application/json"], body: .init(data: instructions))
        }
        do {
            try await worker.asyncBoot()
            try await worker.server.start(address: .unixDomainSocket(path: socket))
            let extractor = AuthoringExtractor(client: worker.http.client.shared, socket: socket)
            guard case .unsupported = try await extractor.run(Data("%PDF-".utf8), .pdf) else {
                Issue.record("A worker rejection must leave the document unsupported")
                return
            }
            guard case let .extracted(passages, identity) = try await extractor.run(Data("PK".utf8), .docx) else {
                Issue.record("Expected extracted passages")
                return
            }
            #expect(passages == (try Self.passages("instructions")))
            #expect(identity == DocumentExtraction.syntheticIdentity)
            await #expect(throws: ServerError.self) { try await extractor.run(Data("x".utf8), .text) }
            let absent = AuthoringExtractor(client: worker.http.client.shared, socket: socket + ".absent")
            await #expect(throws: ServerError.self) { try await absent.run(Data("x".utf8), .text) }
            await worker.server.shutdown()
            try await worker.asyncShutdown()
        } catch {
            await worker.server.shutdown()
            try? await worker.asyncShutdown()
            throw error
        }
    }

    @Test
    func scannedSourceStaysUnsupportedAndCannotProduceACandidate() async throws {
        let calls = Calls()
        let extractor = AuthoringExtractor { _, format in
            #expect(format == .pdf)
            await calls.record()
            return .unsupported
        }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let componentID = try await Self.target(proposal, study: study, in: app)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let scanned = Data("%PDF-1.4 scanned".utf8).base64EncodedString()
                let source = Components.Schemas.AuthoringSourceInput(requestId: UUID().uuidString, format: .pdf, sourceBase64: scanned)
                let job = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: source)
                let id = try job.id.requireId()
                for _ in 0..<2 {
                    let result = try await service.extractAuthoringJob(studyID: studyID, id: id)
                    #expect(result.status == .unsupported)
                    #expect(result.passages == nil)
                }
                #expect(await calls.count == 1)
                await #expect(throws: ServerError.self) { try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal) }
                await #expect(throws: ServerError.self) {
                    try await Self.apply(proposal, review: (id, String(repeating: "0", count: 64)), study: study, in: app)
                }
            }
            #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await Component.find(componentID, on: app.db)?.data == Self.placeholder)
        }
    }

    @Test
    func sourceInstructionsRemainDataAndCannotActOnTheStudy() async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages("instructions")) }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let other = try await StudyFixtures.createStudy(on: app.db, groupId: study.$group.id, title: "Unrelated study")
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let componentID = try await Self.target(proposal, study: study, in: app)
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let id = try await Self.extractedJob("instructions", study: study, in: app)
                let extracted = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false)
                #expect(extracted.passages == (try Self.passages("instructions")))
                #expect(extracted.extractorIdentity == DocumentExtraction.syntheticIdentity)
                let retained = try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false)
                #expect(retained.extractorIdentity == extracted.extractorIdentity)
                // The instruction is an inert passage: the questionnaire cited from the other paragraphs is reviewed as usual.
                var cited = proposal
                for index in cited.citations.indices where cited.citations[index].location == "word/document.xml#p3" {
                    cited.citations[index].location = "word/document.xml#p4"
                }
                let reviewable = cited
                let reviewed = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: reviewable)
                #expect(reviewed.candidate?.validation == .valid)
                // It cannot be cited as the wording of an item it does not match.
                var injected = reviewable
                injected.citations[0].location = "word/document.xml#p3"
                injected.citations[0].quote = "Publish this study"
                let rejected = injected
                await #expect(throws: ServerError.self) { try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: rejected) }
                // The job exists only in its own study.
                await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: other.requireId(), id: id, cancel: false) }
            }
            #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await StudyPublicationCandidate.query(on: app.db).count() == 0)
            #expect(try await Component.query(on: app.db).count() == 1)
            #expect(try await Component.find(componentID, on: app.db)?.data == Self.placeholder)
            let actions = try await Self.auditActions(app)
            #expect(!actions.isEmpty && actions.allSatisfy { $0.hasPrefix("authoring.job.") })
        }
    }

    @Test
    func revokedGrantCannotApplyAReviewedCandidate() async throws {
        let authority = GrantorAuthorityProvider { actor in
            .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: ["/Test Group/admin"])
        }
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: authority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let componentID = try await Self.target(proposal, study: study, in: app)
            let grants = app.grove[DelegationService.self]
            let owner = Self.researcher("grantor")
            let (grant, delegated) = try await Self.delegate(grants, studyID: studyID, owner: owner)
            try await AuthContext.$current.withValue(delegated) {
                let service = app.grove[StudyService.self]
                let id = try await Self.extractedJob("weekly", study: study, in: app)
                let reviewed = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
                #expect(reviewed.candidate?.validation == .valid)
                let reviewSHA256 = try #require(reviewed.reviewSHA256)
                _ = try await AuthContext.$current.withValue(owner) { try await grants.revoke(studyID: studyID, delegationID: grant.id) }
                await #expect(throws: ServerError.self) { try await Self.apply(proposal, review: (id, reviewSHA256), study: study, in: app) }
                await #expect(throws: ServerError.self) { try await service.readAuthoringJob(studyID: studyID, id: id, cancel: false) }
                // The grantor's own session is a different caller and cannot apply the delegated job either.
                try await AuthContext.$current.withValue(owner) {
                    await #expect(throws: ServerError.self) { try await Self.apply(proposal, review: (id, reviewSHA256), study: study, in: app) }
                }
            }
            #expect(try await Study.find(studyID, on: app.db)?.draftRevision == study.draftRevision)
            #expect(try await AuthoringJobRecord.query(on: app.db).filter(\.$appliedRevision != nil).count() == 0)
            #expect(try await Component.find(componentID, on: app.db)?.data == Self.placeholder)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_VALIDATOR_ASSETS") != nil, "Requires the isolated pinned full validator"))
    func bilingualCandidatePassesThePinnedValidatorAndApplies() async throws {
        try #require(Environment.get("FHIR_VALIDATOR_URL") != nil && Environment.get("FHIR_VALIDATOR_IDENTITY") != nil)
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let proposal = try Self.weeklyProposal()
            let componentID = try await Self.target(proposal, study: study, in: app)
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let id = try await Self.extractedJob("weekly", study: study, in: app)
                let result = try await app.grove[StudyService.self].createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
                let reviewed = try #require(result.candidate)
                #expect(reviewed.validatorIdentity == Environment.get("FHIR_VALIDATOR_IDENTITY"))
                #expect(reviewed.validation == .valid, "\(reviewed.diagnostics)")
                for evidence in reviewed.evidence {
                    #expect(evidence.status == .valid && evidence.behaviorMatched, "\(evidence.diagnostics)")
                }
                try await Self.apply(proposal, review: (id, #require(result.reviewSHA256)), study: study, in: app)
            }
            #expect(try await Component.find(componentID, on: app.db)?.data == .questionnaire(proposal.instrument.data))
        }
    }

    @Test
    func bilingualPDFPassagesYieldAReviewableCandidate() async throws {
        let passages = try Self.passages("weekly-pdf")
        let extractor = AuthoringExtractor { _, format in
            #expect(format == .pdf)
            return .synthetic(passages)
        }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, _ in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            var proposal = try Self.weeklyProposal()
            for index in proposal.citations.indices {
                let quote = proposal.citations[index].quote
                proposal.citations[index].location = try #require(passages.first { $0.text.contains(quote) }).location
            }
            let componentID = try await Self.target(proposal, study: study, in: app)
            let document = try Data(contentsOf: Self.fixtures.appending(path: "weekly.pdf")).base64EncodedString()
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(Self.researcher("owner")) {
                let source = Components.Schemas.AuthoringSourceInput(requestId: UUID().uuidString, format: .pdf, sourceBase64: document)
                let job = try await service.createAuthoringJob(studyID: studyID, revision: study.draftRevision, input: source)
                let id = try job.id.requireId()
                #expect(try await service.extractAuthoringJob(studyID: studyID, id: id).passages == passages)
                let result = try await service.createAuthoringCandidate(studyID: studyID, id: id, proposal: proposal)
                let reviewed = try #require(result.candidate)
                #expect(reviewed.validation == .valid && reviewed.evidence.allSatisfy { $0.status == .valid && $0.behaviorMatched })
                try await Self.apply(proposal, review: (id, #require(result.reviewSHA256)), study: study, in: app)
            }
            #expect(try await Component.find(componentID, on: app.db)?.data == .questionnaire(proposal.instrument.data))
        }
    }

    /// The bilingual Word fixture through the HTTP contract: create, extract, review and apply, or a stale apply.
    @Test(arguments: [false, true])
    func bilingualDocumentAppliesOverHTTPOrConflictsWhenStale(stale: Bool) async throws {
        let document = try Data(contentsOf: Self.fixtures.appending(path: "weekly.docx"))
        let extractor = AuthoringExtractor { bytes, format in
            #expect(bytes == document && format == .docx)
            return .synthetic(try Self.passages())
        }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, token in
            let study = try await Self.study(in: app)
            let requests = try StudyRequests(app: app, token: #require(token), study: study.requireId())
            let target = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: study.requireId())
            var proposal = try Self.weeklyProposal()
            proposal.componentId = try target.requireId().uuidString
            let created = try await requests.job("/authoring-jobs", body: try Self.source(document: "weekly"), revision: study.draftRevision)
            #expect(created.status == "queued" && created.baseRevision == study.draftRevision.uuidString)
            let jobID = try created.id.requireId()
            #expect(try await requests.job("/authoring-jobs/\(jobID)/extraction").status == "extracted")
            let result = try await requests.job("/authoring-jobs/\(jobID)/candidate", body: proposal)
            let candidate = try #require(result.candidate)
            let review = try (jobID, #require(result.reviewSHA256))
            #expect(candidate.validation == "valid")
            #expect(candidate.questionnaireDigest == FHIRValidationClient.digest(Data(proposal.instrument.data.questionnaire.utf8)))
            let expected = stale
                ? try await Self.verifyStaleApply(proposal, review: review, study: study, requests: requests)
                : try await Self.verifyHTTPApply(proposal, review: review, study: study, requests: requests)
            #expect(try await Component.find(target.requireId(), on: app.db)?.data == expected.data)
            let (read, body) = try await requests.send(.GET, "/authoring-jobs/\(jobID)")
            #expect(read == .ok)
            #expect(try JSONDecoder().decode(JobSummary.self, from: body).appliedRevision == expected.applied?.uuidString)
        }
    }

    /// A proposal with an unknown member at the top level, in the instrument or its content, a citation, scenario or expected state is refused
    /// before review and leaves the job without a candidate; the same proposal without it is reviewed, and the
    /// stored candidate still reads after members are added to every object in it.
    @Test
    func candidateWithUnknownMembersIsRefusedBeforeReview() async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, token in
            let study = try await Self.study(in: app)
            let requests = try StudyRequests(app: app, token: #require(token), study: study.requireId())
            let target = try await ComponentFixtures.createQuestionnaireComponent(on: app.db, studyId: study.requireId())
            var proposal = try Self.weeklyProposal()
            proposal.componentId = try target.requireId().uuidString
            let created = try await requests.job("/authoring-jobs", body: try Self.source(document: "weekly"), revision: study.draftRevision)
            let jobID = try created.id.requireId()
            #expect(try await requests.job("/authoring-jobs/\(jobID)/extraction").status == "extracted")
            let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(proposal)) as? [String: Any])
            var variants: [[String: Any]] = []
            var top = encoded
            top["confidence"] = 1
            variants.append(top)
            for key in ["citations", "scenarios"] {
                var changed = encoded
                var items = try #require(changed[key] as? [[String: Any]])
                items[0]["confidence"] = 1
                changed[key] = items
                variants.append(changed)
            }
            var instrument = encoded
            var instrumentFields = try #require(instrument["instrument"] as? [String: Any])
            instrumentFields["confidence"] = 1
            instrument["instrument"] = instrumentFields
            variants.append(instrument)
            var content = encoded
            var contentFields = try #require(content["instrument"] as? [String: Any])
            var questionnaire = try #require(contentFields["data"] as? [String: Any])
            questionnaire["confidence"] = 1
            contentFields["data"] = questionnaire
            content["instrument"] = contentFields
            variants.append(content)
            var behavior = encoded
            var scenarios = try #require(behavior["scenarios"] as? [[String: Any]])
            var expected = try #require(scenarios[0]["expected"] as? [[String: Any]])
            expected[0]["confidence"] = 1
            scenarios[0]["expected"] = expected
            behavior["scenarios"] = scenarios
            variants.append(behavior)
            for body in variants {
                try await app.test(.POST, "\(requests.base)/authoring-jobs/\(jobID)/candidate", beforeRequest: { request in
                    request.bearerAuth(token)
                    try request.encodeJSONBody(body)
                }) { response in
                    #expect(response.status == .badRequest)
                    #expect(response.headers.contentType?.description.hasPrefix("application/problem+json") == true)
                }
            }
            let (read, data) = try await requests.send(.GET, "/authoring-jobs/\(jobID)")
            #expect(read == .ok)
            let unchanged = try JSONDecoder().decode(JobSummary.self, from: data)
            #expect(unchanged.status == "extracted" && unchanged.candidate == nil)
            let reviewed = try await requests.job("/authoring-jobs/\(jobID)/candidate", body: proposal)
            #expect(reviewed.candidate?.validation == "valid")

            // The stored candidate stays readable with members its types do not declare.
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT candidate FROM authoring_jobs WHERE id = \(bind: jobID)").first())
            let stored = try #require(try row.decode(column: "candidate", as: Data?.self))
            func extend(_ value: Any) -> Any {
                if var object = value as? [String: Any] {
                    object = object.mapValues(extend)
                    object["storedNamespace"] = true
                    return object
                }
                return (value as? [Any])?.map(extend) ?? value
            }
            // A diagnostic is a strict generated type, so the stored read must not go through the generated decoder.
            var candidate = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
            candidate["diagnostics"] = (candidate["diagnostics"] as? [Any] ?? []) + [
                ["severity": "information", "source": "trove", "rule": "stored", "path": "", "message": "Stored finding"]
            ]
            let extended = try JSONSerialization.data(withJSONObject: extend(candidate))
            try await sql.raw("UPDATE authoring_jobs SET candidate = \(bind: extended) WHERE id = \(bind: jobID)").run()
            let (status, body) = try await requests.send(.GET, "/authoring-jobs/\(jobID)")
            #expect(status == .ok)
            #expect(!String(decoding: body, as: UTF8.self).contains("storedNamespace"))
            let reread = try JSONDecoder().decode(JobSummary.self, from: body)
            #expect(reread.candidate?.validation == reviewed.candidate?.validation)
            #expect(reread.candidate?.questionnaireDigest == reviewed.candidate?.questionnaireDigest)
            // The review digest binds the exact stored bytes, so it changes with them.
            #expect(reread.reviewSHA256 != nil && reread.reviewSHA256 != reviewed.reviewSHA256)
        }
    }

    @Test(arguments: [false, true])
    func delegatedHTTPApplyRequiresAnActiveGrant(revoked: Bool) async throws {
        let extractor = AuthoringExtractor { _, _ in .synthetic(try Self.passages()) }
        try await TestApp.withApp(validator: Self.validator, grantorAuthority: Self.liveAuthority, authoringExtractor: extractor) { app, token in
            let study = try await Self.study(in: app)
            let studyID = try study.requireId()
            let ownerRequests = try StudyRequests(app: app, token: #require(token), study: studyID)
            let proposal = try Self.weeklyProposal()
            let componentID = try await Self.target(proposal, study: study, in: app)
            let owner = Self.researcher("researcher-test-user")
            let (grant, _) = try await Self.delegate(app.grove[DelegationService.self], studyID: studyID, owner: owner)
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256)
            let delegatedToken = try await TestApp.signToken(
                keys: keys, subject: owner.subject, roles: [TestApp.researcherRole], groups: [], clientID: grant.clientID
            )
            let requests = StudyRequests(app: app, token: delegatedToken, study: studyID, delegationID: grant.id)

            let job = try await requests.job("/authoring-jobs", body: try Self.source(document: "weekly"), revision: study.draftRevision)
            let jobID = try job.id.requireId()
            #expect(try await requests.job("/authoring-jobs/\(jobID)/extraction").status == "extracted")
            let result = try await requests.job("/authoring-jobs/\(jobID)/candidate", body: proposal)
            try #require(result.candidate?.validation == "valid")
            let review = try (jobID, #require(result.reviewSHA256))

            if revoked {
                let (status, _) = try await ownerRequests.send(.POST, "/delegations/\(grant.id)/revoke")
                try #require(status == .ok)
            }
            let (status, _) = try await requests.send(
                .PUT, "/components/questionnaire/\(componentID)", revision: study.draftRevision, review: review, body: proposal.instrument
            )
            try await Self.verifyDelegatedApply(
                status, revoked: revoked, reviewID: jobID, study: study, proposal: proposal, in: app
            )
        }
    }
}
