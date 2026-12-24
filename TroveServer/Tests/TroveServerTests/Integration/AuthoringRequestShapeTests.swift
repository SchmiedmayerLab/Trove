// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension AuthoringJobTests {
    private static func unknownMemberVariants(of proposal: Components.Schemas.AuthoringCandidateInput) throws -> [[String: Any]] {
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
        return variants
    }

    private static func verifyUnknownMembersRejected(
        in requests: StudyRequests, jobID: UUID, proposal: Components.Schemas.AuthoringCandidateInput
    ) async throws {
        for body in try Self.unknownMemberVariants(of: proposal) {
            try await requests.app.test(.POST, "\(requests.base)/authoring-jobs/\(jobID)/candidate", beforeRequest: { request in
                request.bearerAuth(requests.token)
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
    }

    private static func verifyStoredCandidateRead(in requests: StudyRequests, jobID: UUID, reviewed: JobSummary) async throws {
        // The stored candidate stays readable with members its types do not declare.
        let sql = try #require(requests.app.db as? any SQLDatabase)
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
            try await Self.verifyUnknownMembersRejected(in: requests, jobID: jobID, proposal: proposal)
            let reviewed = try await requests.job("/authoring-jobs/\(jobID)/candidate", body: proposal)
            #expect(reviewed.candidate?.validation == "valid")

            try await Self.verifyStoredCandidateRead(in: requests, jobID: jobID, reviewed: reviewed)
        }
    }
}
