// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension HostedAuthoringFlowTests {
    enum TerminalCounters: Sendable {
        case complete
        case missingInput
        case nullInput
        case missingOutput
        case missingUsage
        case nullUsage
        case missingUsageAfterOverrun
        case missingTerminalEvent

        static let provisionalOutput = 200

        private var usageMember: String {
            switch self {
            case .complete: Self.usage(input: "100", output: "300")
            case .missingInput: Self.usage(input: nil, output: "300")
            case .nullInput: Self.usage(input: "null", output: "300")
            case .missingOutput: Self.usage(input: "100", output: nil)
            case .nullUsage: #","usage":null"#
            case .missingUsage, .missingUsageAfterOverrun, .missingTerminalEvent: ""
            }
        }

        var provisionalInput: Int { self == .missingUsageAfterOverrun ? 4097 : 75 }

        private static func usage(input: String?, output: String?) -> String {
            let members = [
                input.map { #""input_tokens":\#($0)"# },
                #""input_tokens_details":{"cached_tokens":0}"#,
                output.map { #""output_tokens":\#($0)"# },
                #""output_tokens_details":{"reasoning_tokens":0}"#,
                #""total_tokens":400"#
            ]
            return #","usage":{"# + members.compactMap(\.self).joined(separator: ",") + "}"
        }

        func events(proposal: String) -> String {
            // Provisional usage models a gateway that reports it early; the API itself sends "usage": null here.
            let provisional = #"{"input_tokens":\#(provisionalInput),"output_tokens":\#(Self.provisionalOutput)}"#
            let response = #""id":"synthetic-response","object":"response""#
            let item = #""item_id":"msg_synthetic","output_index":0,"content_index":0"#
            var events = [
                (
                    "response.created",
                    #"{"type":"response.created","sequence_number":0,"response":{\#(response),"status":"in_progress","usage":\#(provisional)}}"#
                ),
                (
                    "response.output_text.delta",
                    #"{"type":"response.output_text.delta","sequence_number":1,\#(item),"delta":\#(proposal),"logprobs":[]}"#
                ),
                (
                    "response.output_text.done",
                    #"{"type":"response.output_text.done","sequence_number":2,\#(item),"text":\#(proposal),"logprobs":[]}"#
                )
            ]
            if self != .missingTerminalEvent {
                events.append((
                    "response.completed",
                    #"{"type":"response.completed","sequence_number":3,"response":{\#(response),"status":"completed"\#(usageMember)}}"#
                ))
            }
            return events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined()
        }
    }

    static func verifyMissingTerminalUsage(
        _ counters: TerminalCounters, target: HostedJobTarget, database: any Database
    ) async throws {
        let jobID = try #require(UUID(uuidString: target.jobID))
        let job = try #require(try await AuthoringJobRecord.find(jobID, on: database))
        #expect(job.candidate == nil)
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql
            .raw("""
                SELECT outcome, settled_at, measured_input, measured_output FROM hosted_authoring_attempts WHERE job_id = \(bind: jobID)
                """)
            .all()
        try #require(rows.count == 1)
        let row = rows[0]
        let overrun = counters == .missingUsageAfterOverrun
        #expect(try row.decode(column: "outcome", as: String?.self) == (overrun ? "uncertain" : nil))
        #expect((try row.decode(column: "settled_at", as: Int64?.self) != nil) == overrun)
        #expect(try row.decode(column: "measured_input", as: Int?.self) == (overrun ? counters.provisionalInput : nil))
        #expect(try row.decode(column: "measured_output", as: Int?.self) == (overrun ? TerminalCounters.provisionalOutput : nil))
    }
}
