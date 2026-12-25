//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
@testable import TroveServer


struct RestoreOperatorTests {
    private static let digest = String(repeating: "0a", count: 32)
    private static let role = "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer"
    private static let invalidARNs: [String] = [
        "", "operator", "\(role)", "\(role)/", "\(role)/o", "\(role)/operator/more", "\(role)/operator\n", " \(role)/operator",
        "\(role)/op erator", "\(role)/op'erator", "\(role)/\u{212A}elvin", "\(role)/\(String(repeating: "o", count: 65))",
        "arn:aws:iam::111122223333:user/operator", "arn:aws:iam::111122223333:root",
        "arn:aws:sts::11112222333:assumed-role/trove-dev-deployer/operator"
    ]
    private static let invalidRecords: [String] = [
        "", ",", "reset", "reset=", "=\(digest)", "\(digest)", "reset=\(digest)0", "reset=\(digest.uppercased())",
        "reset=\(digest),", "Reset=\(digest)", "reset =\(digest)", "reset=\(digest)\n", "reset.json=\(digest)",
        "reset=\(digest),reset=\(digest)", "restore=\(digest),close=\(digest)",
        ["a", "b", "c", "d", "e", "f", "g", "h", "i"].map { "\($0)=\(digest)" }.joined(separator: ",")
    ]

    static func restoreOperator(session: String) throws -> RestoreOperator {
        try .init(arn: "\(role)/\(session)", records: "close=\(digest),restore=\(digest)")
    }

    @Test
    func bothOptionsAreRequiredTogether() throws {
        let expected = try Self.restoreOperator(session: "operator")
        #expect(try RestoreOperator.parse(arn: expected.arn, records: expected.records) == expected)
        #expect(try RestoreOperator.parse(arn: nil, records: nil) == nil)
        #expect(throws: RestoreOperator.Failure.incomplete) { try RestoreOperator.parse(arn: expected.arn, records: nil) }
        #expect(throws: RestoreOperator.Failure.incomplete) { try RestoreOperator.parse(arn: nil, records: expected.records) }
    }

    @Test(arguments: invalidARNs)
    func onlyAnAssumedRoleSessionNamesAnOperator(arn: String) {
        #expect(throws: RestoreOperator.Failure.operatorARN) { try RestoreOperator(arn: arn, records: "reset=\(Self.digest)") }
    }

    @Test(arguments: invalidRecords)
    func malformedRecordsAreRefused(records: String) {
        #expect(throws: RestoreOperator.Failure.records) { try RestoreOperator(arn: "\(Self.role)/operator", records: records) }
    }

    /// The longest accepted values fit the limits of an audit event.
    @Test
    func theEventNamesTheOperatorAndTheRecords() throws {
        let generation = DatabaseGeneration(id: UUID())
        let context = AuditEvent.Context.restoreReconciliation()
        let records = ["a", "b", "c", "d", "e", "f", "g", "h"].map { String(repeating: $0, count: 32) + "=" + Self.digest }.joined(separator: ",")
        let name = String(repeating: "o", count: 64)
        let longest = try RestoreOperator(arn: "arn:aws:sts::111122223333:assumed-role/\(name)/\(name)", records: records)
        let event = RestoreReconciliation.event(generation, .init(erasedJobs: .max, settledReservations: .max), longest, context: context)
        try event.validate()
        #expect(event.context.actor.subject == "restore-reconciliation")
        #expect(event.context.initiator?.issuer == "urn:trove:aws")
        #expect(event.context.initiator?.subject == longest.arn)
        #expect(event.target.version == "erased-jobs/\(Int.max)/settled-reservations/\(Int.max)/records/\(records)")

        let local = RestoreReconciliation.event(generation, .init(), nil, context: context)
        try local.validate()
        #expect(local.context.initiator == nil)
        #expect(local.target.version == "erased-jobs/0/settled-reservations/0")
    }
}
