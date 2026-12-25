// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
@testable import TroveServer
import Vapor


/// The command's report, which the operator Job logs and whose failure makes the sync run the Job again.
extension InferenceProvisioningTests {
    private final class RecordingConsole: Console {
        private let recorded = Mutex<[String]>([])

        let size = (width: 0, height: 0)

        var lines: [String] {
            recorded.withLock { $0 }
        }

        var userInfo: [AnySendableHashable: any Sendable] {
            get { [:] }
            set { Issue.record("Unexpected console state: \(newValue.count)") }
        }

        func input(isSecure: Bool) -> String {
            Issue.record("The command asks for no input")
            return ""
        }

        func output(_ text: ConsoleText, newLine: Bool) {
            recorded.withLock { $0.append(text.description) }
        }

        func report(error: String, newLine: Bool) {
            recorded.withLock { $0.append(error) }
        }

        func clear(_ type: ConsoleClear) {}
    }

    @Test(arguments: [
        ("ResourceExistsException", "delete it without recovery"), ("InvalidRequestException", "delete it without recovery"),
        ("ThrottlingException", "The next run writes again")
    ])
    func aRefusedWriteFailsTheCommandAfterItsReport(code: String, hint: String) throws {
        let console = RecordingConsole()
        #expect(throws: ProvisionInferenceCommand.Failure.refused) {
            try ProvisionInferenceCommand.conclude(
                .init(registrations: [.unchanged, .registered], credentials: [.kept, .refused(code)]), allowances: 1, teams: nil, on: console
            )
        }
        #expect(console.lines.contains("Inference routes: 1 registered, 0 advanced, 1 unchanged."))
        #expect(console.lines.contains("Inference credentials kept: 1."))
        #expect(console.lines.contains { $0.contains(code) && $0.contains(hint) })
        #expect(console.lines.contains("Inference assignments: 0 created; default unchanged; 0 teams granted the default."))
    }

    @Test
    func workForAnAdministratorIsReportedWithoutFailingTheCommand() throws {
        let console = RecordingConsole()
        try ProvisionInferenceCommand.conclude(
            .init(credentials: [.unconfirmed, .previousRevoked], missingTeams: [Self.absent]), allowances: 0, teams: nil, on: console
        )
        #expect(console.lines.contains { $0.contains("could not be recovered: 1. A platform administrator revokes each") })
        #expect(console.lines.contains { $0.contains("revoked the previous generation's: 1.") })
        #expect(console.lines.contains { $0.contains("teams that do not exist: 1, 1 not in INITIAL_TEAMS") })
        // The output names no identifier.
        #expect(!console.lines.contains { $0.lowercased().contains(Self.absent.uuidString.lowercased()) })
    }
}
