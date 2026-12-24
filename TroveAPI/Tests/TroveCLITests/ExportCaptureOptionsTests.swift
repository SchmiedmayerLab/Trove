// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
import TroveAPIClient
import TroveAPITypes
@testable import TroveCLI


private actor CaptureTransport: ClientTransport {
    let study: UUID
    let export = UUID()
    let scope: Components.Schemas.FrozenExportScope?
    let versions: Components.Schemas.StudyDataVersions
    private(set) var requestBody: Data?
    private var rawBoundaries: [String: String] = [:]

    init(study: UUID, scope: Components.Schemas.FrozenExportScope?, versions: Components.Schemas.StudyDataVersions = .current) {
        self.study = study
        self.scope = scope
        self.versions = versions
    }

    func setRawBoundaries(_ boundaries: [String: String]) {
        rawBoundaries = boundaries
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        let capture = operationID == Operations.CreateStudyExport.id
        let path = "/studies/\(study.uuidString)/exports"
        if capture {
            try #require(request.path == path)
            requestBody = try await Data(collecting: #require(body), upTo: 512 * 1024)
        } else {
            try #require(operationID == Operations.ExecuteStudyExport.id)
            try #require(request.path == path + "/\(export.uuidString)/execution?background=true")
        }
        let manifest = Components.Schemas.FrozenExport(
            id: export.uuidString,
            studyId: study.uuidString,
            versions: versions,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scope: scope,
            status: capture ? .queued : .ready,
            outputCount: 0,
            codebook: [],
            exclusions: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(TroveDateTranscoder().encode(date))
        }
        var data = try encoder.encode(manifest)
        if !rawBoundaries.isEmpty {
            var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var wireScope = try #require(json["scope"] as? [String: Any])
            for (key, value) in rawBoundaries {
                wireScope[key] = value
            }
            json["scope"] = wireScope
            data = try JSONSerialization.data(withJSONObject: json)
        }
        return (.init(status: .ok, headerFields: [.cacheControl: "no-store", .contentType: "application/json"]), HTTPBody(data))
    }
}


struct ExportCaptureOptionsTests {
    @Test
    func defaultOmitsScopeAndExplicitEmptySelectionRemainsEmpty() throws {
        #expect(try ExportCaptureOptions.parse([]).value() == nil)
        let explicit = try #require(try ExportCaptureOptions.parse(["--no-measurements", "--no-subjects"]).value())
        #expect(!explicit.allMeasurements && explicit.measurementTypes == nil)
        #expect(explicit.subjectIds?.isEmpty == true)
        #expect(explicit.tasksAndQuestionnaires && explicit.clinicalDocuments)
    }

    @Test
    func sendsSelectedScopeAtCaptureWithExactTimestampPrecision() async throws {
        let study = UUID()
        let request = UUID()
        let subject = UUID()
        let profile = "https://catalog.example.test/ObservationExample"
        let end = "2027-01-01T09:00:00.123456Z"
        let capture = try ExportCaptureOptions.parse([
            "--no-tasks", "--no-clinical-documents", "--measurement", profile + "|source-A", "--measurement", "urn:example:alternate",
            "--start", "2027-01-01T08:00:00Z", "--end", end, "--subject", subject.uuidString
        ])
        let selection = try #require(try capture.value())
        var reported = selection
        reported.measurementTypes?.reverse()
        reported.subjectIds = [subject.uuidString]
        let transport = CaptureTransport(study: study, scope: reported)
        await transport.setRawBoundaries(["end": "2027-01-01T10:00:00.123456+01:00"])
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
        _ = try await client.createStudyExport(study, requestID: request, versions: .current, scope: selection)
        let data = try #require(await transport.requestBody)
        let input = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sent = try #require(input["scope"] as? [String: Any])
        #expect(input["requestId"] as? String == request.uuidString)
        #expect(sent["tasksAndQuestionnaires"] as? Bool == false)
        #expect(sent["allMeasurements"] as? Bool == false)
        #expect(sent["clinicalDocuments"] as? Bool == false)
        #expect(sent["subjectIds"] as? [String] == [subject.uuidString.lowercased()])
        #expect(sent["start"] as? String == "2027-01-01T08:00:00.000000Z")
        #expect(sent["end"] as? String == end)
        #expect(sent["measurementTypes"] as? [[String: String]] == [
            ["profile": profile, "sourceTypeIdentifier": "source-A"],
            ["profile": "urn:example:alternate"]
        ])
    }

    @Test(arguments: [
        ["--no-measurements", "--measurement", "urn:example:profile"],
        ["--no-subjects", "--subject", "11111111-1111-4111-8111-111111111111"],
        ["--measurement", ""],
        ["--measurement", "relative/path"],
        ["--measurement", "urn:example:profile|"],
        ["--start", "tomorrow"],
        ["--start", "2027-02-29T00:00:00Z"],
        ["--start", "1500-02-29T00:00:00Z"],
        ["--start", "1582-10-10T00:00:00Z"],
        ["--start", "1582-10-15T00:00:00+00:01"],
        ["--start", "2027-01-01T00:00:00+24:00"],
        ["--start", "2027-01-01T00:00:00Z trailing"],
        ["--start", "2027-01-01T00:00:00.1234565Z"],
        ["--start", "2500-01-01T00:00:00.000001Z"],
        ["--start", "2027-01-01T09:00:00.123456+01:00", "--end", "2027-01-01T08:00:00.123456Z"],
        ["--start", "2027-01-01T09:00:00Z", "--end", "2027-01-01T09:00:00Z"]
    ])
    func rejectsInvalidOrAmbiguousScopeBeforeAnyRequest(arguments: [String]) throws {
        let capture = try ExportCaptureOptions.parse(arguments)
        #expect(throws: CLIError.invalidInput) { try capture.value() }
    }

    @Test
    func preservesAnExactOneMicrosecondWindowAcrossOffsets() throws {
        let capture = try ExportCaptureOptions.parse([
            "--start", "2027-01-01T09:00:00.123455+01:00", "--end", "2027-01-01T08:00:00.123456Z"
        ])
        let scope = try #require(try capture.value())
        let start = try #require(scope.start)
        let end = try #require(scope.end)
        let transcoder = TroveDateTranscoder()
        #expect(try transcoder.encode(start) == "2027-01-01T08:00:00.123455Z")
        #expect(try transcoder.encode(end) == "2027-01-01T08:00:00.123456Z")
    }

    @Test(arguments: [
        ["2027-01-01t00:00:00.123456+23:59", "2026-12-31T00:01:00.123456Z"],
        ["2027-12-31T23:59:58-23:59", "2028-01-01T23:58:58.000000Z"],
        ["1582-10-14T23:59:00-00:01", "1582-10-15T00:00:00.000000Z"],
        ["2000-03-01T00:00:00+00:01", "2000-02-29T23:59:00.000000Z"],
        ["1900-03-01T00:00:00+00:01", "1900-02-28T23:59:00.000000Z"],
        ["2000-12-31T23:59:59.999999z", "2000-12-31T23:59:59.999999Z"]
    ])
    func preservesGregorianBoundaries(example: [String]) throws {
        let capture = try ExportCaptureOptions.parse(["--start", example[0]])
        let start = try #require(try capture.value()?.start)
        #expect(try TroveDateTranscoder().encode(start) == example[1])
    }

    @Test(arguments: ["start", "end"])
    func refusesLossyCaptureReceipt(boundary: String) async throws {
        let study = UUID()
        let selection = try #require(try ExportCaptureOptions.parse(["--" + boundary, "2500-01-01T00:00:00.000002Z"]).value())
        let transport = CaptureTransport(study: study, scope: selection)
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
        await transport.setRawBoundaries([boundary: "2500-01-01T00:00:00.000001Z"])
        await #expect(throws: CLIError.requestFailed) {
            try await client.createStudyExport(study, requestID: UUID(), versions: .current, scope: selection)
        }
    }

    @Test(arguments: ["2500-01-01T00:00:00.000001Z", "2500-01-01T00:00:00.000004Z"])
    func refusesChangedExecutionReceipt(reportedStart: String) async throws {
        let study = UUID()
        let selection = try #require(try ExportCaptureOptions.parse(["--start", "2500-01-01T00:00:00.000002Z"]).value())
        let transport = CaptureTransport(study: study, scope: selection)
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
        let (receipt, id) = try await client.createStudyExport(study, requestID: UUID(), versions: .current, scope: selection)
        let ready = try await client.prepareStudyExport(study, export: id, captured: receipt, maximumReads: 1, report: { _ in })
        #expect(ready.status == .ready)

        await transport.setRawBoundaries(["start": reportedStart])
        await #expect(throws: CLIError.exportPreparationFailed(id, .requestFailed)) {
            try await client.prepareStudyExport(study, export: id, captured: receipt, maximumReads: 1, report: { _ in })
        }
    }

    @Test(arguments: ["missing", "broader", "other-versions"])
    func refusesAnUnconfirmedCaptureReceipt(problem: String) async throws {
        let selection = try #require(try ExportCaptureOptions.parse(["--no-tasks"]).value())
        let study = UUID()
        let reported: Components.Schemas.FrozenExportScope? = switch problem {
        case "missing": nil
        case "broader": Components.Schemas.FrozenExportScope(tasksAndQuestionnaires: true, allMeasurements: true, clinicalDocuments: true)
        default: selection
        }
        let transport = CaptureTransport(study: study, scope: reported, versions: problem == "other-versions" ? .history : .current)
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
        await #expect(throws: CLIError.requestFailed) {
            try await client.createStudyExport(study, requestID: UUID(), versions: .current, scope: selection)
        }
    }
}
