//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Vapor


/// The database operator's last step before a new or restored database is served: `restore reconcile`. It uses the schema
/// owner's login, which alone may write the generation, and is not exposed through HTTP. The output names the generation
/// and counts.
struct RestoreCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "step", help: "reconcile") var step: String
        @Option(name: "operator", help: "ARN of the AWS role session that runs the recovery or reset") var operatorARN: String?
        @Option(name: "records", help: "Digests of the retained operator records, NAME=SHA256 separated by commas") var records: String?
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case usage

        var description: String { "Usage: restore reconcile [--operator ARN --records NAME=SHA256,...]" }
    }

    static let name = "restore"

    let auditConfiguration: AuditConfiguration

    var help: String {
        "Erase unapplied authoring jobs, settle open hosted inference reservations and record the configured database generation."
    }

    static func summary(_ outcome: RestoreReconciliation.Outcome, generation: DatabaseGeneration) -> String {
        """
        Restore reconciled: database generation \(generation), \(outcome.erasedJobs) authoring jobs erased, \
        \(outcome.settledReservations) inference reservations settled.
        """
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard signature.step == "reconcile" else { throw Failure.usage }
        let restoreOperator = try RestoreOperator.parse(arn: signature.operatorARN, records: signature.records)
        guard let generation = try DatabaseGeneration.configured() else { throw DatabaseGeneration.Failure.notConfigured }
        let outcome = try await RestoreReconciliation.run(
            generation,
            on: context.application.db(.psql),
            auditContext: .restoreReconciliation(configuration: auditConfiguration),
            operatedBy: restoreOperator
        )
        context.console.print(Self.summary(outcome, generation: generation))
    }
}
