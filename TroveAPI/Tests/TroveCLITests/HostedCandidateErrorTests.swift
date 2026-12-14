//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import Testing
@testable import TroveCLI


struct HostedCandidateErrorTests {
    @Test(arguments: [403, 409, 412])
    func hostedCandidateHTTPFailureWritesRecoveryToStderr(http: Int) throws {
        let job = UUID()
        let study = UUID()
        let request = UUID()
        let command = try HostedCandidate.parse([
            job.uuidString, "--study", study.uuidString, "--revision", UUID().uuidString,
            "--component", UUID().uuidString, "--connection", UUID().uuidString, "--request-id", request.uuidString,
            "--server", "https://research.example/api/v0"
        ])
        let pipe = Pipe()
        let status = CLIEntryPoint.writeHTTPFailure(http, hostedRecovery: command.recoveryHint, to: pipe.fileHandleForWriting)
        #expect(status == (http == 403 ? 11 : 12))
        #expect(CLIEntryPoint.writeHTTPFailure(http, hostedRecovery: nil, to: pipe.fileHandleForWriting) == status)
        try pipe.fileHandleForWriting.close()
        let captured = try pipe.fileHandleForReading.readToEnd()
        let data = try #require(captured)
        #expect(data.last == 0x0A)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        try #require(lines.count == 2)
        let errors = try lines.map { line in
            let document = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: [String: Any]])
            return try #require(document["error"])
        }
        for error in errors {
            #expect(error["code"] as? String == (http == 403 ? "forbidden" : "conflict"))
            #expect(error["httpStatus"] as? Int == http)
        }
        let recovery = try #require(errors[0]["recovery"] as? String)
        #expect(recovery.contains("trove job get \(job.uuidString) --study \(study.uuidString)"))
        #expect(recovery.contains("The saved review may be from an earlier attempt."))
        #expect(recovery.contains("Keep request ID \(request.uuidString) for any retry."))
        #expect(errors[1]["recovery"] == nil)
    }
}
