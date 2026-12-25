//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes
@testable import TroveServer


/// The request-boundary shapes and the hand-written content types list their members by hand. Each list must equal the
/// properties of its schema in `openapi.yaml`, so a schema change without a shape update fails here instead of refusing
/// valid requests.
struct RequestShapeSchemaTests {
    private static let contractURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("TroveAPI/openapi.yaml")

    /// The key path of every mapping entry in `openapi.yaml`; scalars, sequences and prose are not represented.
    private static let contract: Set<[String]> = {
        let text = (try? String(contentsOf: contractURL, encoding: .utf8)) ?? ""
        var paths: Set<[String]> = []
        var stack: [(indent: Int, key: String)] = []
        for line in text.split(separator: "\n") {
            let content = line.drop { $0 == " " }
            guard !content.hasPrefix("#"), !content.hasPrefix("-"), let colon = content.firstIndex(of: ":") else { continue }
            let key = content[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            // Prose in descriptions is nested under its description key and never matches a schema path.
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_-.$/{}".contains($0) }) else { continue }
            let indent = line.count - content.count
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            stack.append((indent, key))
            paths.insert(stack.map(\.key))
        }
        return paths
    }()

    private static func properties(_ schema: String, _ path: String...) throws -> Set<String> {
        let prefix = ["components", "schemas", schema] + path + ["properties"]
        let keys = Set(contract.filter { $0.count == prefix.count + 1 && Array($0.prefix(prefix.count)) == prefix }.compactMap(\.last))
        try #require(!keys.isEmpty, "\(prefix.joined(separator: "."))")
        return keys
    }

    @Test
    func authoringProposalShapesMatchTheirSchemas() throws {
        #expect(AuthoringProposalShape.members == (try Self.properties("AuthoringCandidateInput")))
        #expect(AuthoringProposalShape.Instrument.members == (try Self.properties("QuestionnaireComponentInput")))
        #expect(AuthoringProposalShape.Instrument.Content.members == (try Self.properties("QuestionnaireContent")))
        #expect(AuthoringProposalShape.Citation.members == (try Self.properties("AuthoringCandidateInput", "properties", "citations", "items")))
        #expect(AuthoringProposalShape.Scenario.members == (try Self.properties("AuthoringScenario")))
        #expect(AuthoringProposalShape.Scenario.Behavior.members == (try Self.properties("AuthoringBehavior")))
        #expect(AuthoringProposalShape.Scenario.Behavior.Instance.members == (try Self.properties("QuestionnaireScenarioInstance")))
    }

    @Test
    func healthDataComponentShapesMatchTheirSchemas() throws {
        #expect(HealthDataComponentShape.Content.members == (try Self.properties("HealthDataComponentData")))
        #expect(
            HealthDataComponentShape.Content.History.members
                == (try Self.properties("HealthDataComponentData", "properties", "historicalDataCollection"))
        )
    }

    @Test
    func contentTypesMatchTheirSchemas() throws {
        #expect(QuestionnaireContent.members == (try Self.properties("QuestionnaireContent")))
        #expect(InformationalContent.members == (try Self.properties("InformationalContent")))
        #expect(ConsentContent.members == (try Self.properties("ConsentContent")))
        #expect(StudyDetailContent.members == (try Self.properties("StudyDetailContent")))
        #expect(StudyDetailData.members == (try Self.properties("StudyDetailData")))
    }
}


extension RequestShapeSchemaTests {
    /// The server bounds every request body, so every operation with one declares the refusal.
    @Test
    func operationsWithARequestBodyDeclareTheSizeRefusal() throws {
        let operations = Self.contract.filter { $0.count == 4 && $0.first == "paths" && $0.last == "requestBody" }.map { Array($0.dropLast()) }
        try #require(operations.count > 40)
        let undeclared = operations.filter { operation in
            !["413", "default"].contains { Self.contract.contains(operation + ["responses", $0]) }
        }
        #expect(undeclared.isEmpty)
    }

    /// Each of these operations loads the consent timeline of an enrollment and waits for a recorded consent time.
    @Test(arguments: [
        "getParticipantTasks", "startTaskSession", "completeParticipantTask", "failParticipantTask",
        "getStudyParticipantStatus", "getStudyRecording", "getStudyData",
        "createStudyExport", "getStudyExport", "executeStudyExport", "getStudyExportPage", "downloadStudyExport",
        "createStudyExportBrowserDownload", "redeemStudyExportBrowserDownload"
    ])
    func operationsThatWaitForAConsentTimeDeclareTheRetryResponse(operation: String) throws {
        let text = try String(contentsOf: Self.contractURL, encoding: .utf8)
        let start = try #require(text.range(of: "      operationId: \(operation)\n"))
        let rest = text[start.upperBound...]
        let declaration = rest[..<(rest.range(of: "      operationId: ")?.lowerBound ?? rest.endIndex)]
        let response = "        '503':\n          $ref: '#/components/responses/RecordedTimeNotReached'\n"
        #expect(declaration.contains(response))
    }
}
