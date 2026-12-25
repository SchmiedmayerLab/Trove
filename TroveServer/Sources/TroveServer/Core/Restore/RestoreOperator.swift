//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// Who ran the recovery or reset that a reconciliation completes, and the records that its operator retained.
///
/// The recovery tool passes the session that AWS reported for its credentials. The server checks only the form of both.
struct RestoreOperator: Equatable, Sendable {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case incomplete
        case operatorARN
        case records

        var description: String {
            switch self {
            case .incomplete: "Pass --operator and --records together, or neither."
            case .operatorARN: "The operator must be the ARN of an assumed AWS role session."
            case .records: "The records must be 1 to 8 entries NAME=SHA256, separated by commas and ordered by their distinct names."
            }
        }
    }

    /// The ARN of the assumed role session, `arn:aws:sts::ACCOUNT:assumed-role/ROLE/SESSION`.
    let arn: String
    /// The names and SHA-256 digests of the retained records, `NAME=SHA256`, separated by commas and in the order of their names.
    let records: String

    var actor: AuditActor { .init(issuer: "urn:trove:aws", subject: arn) }

    init(arn: String, records: String) throws {
        // The pattern alone also matches characters that Unicode treats as equal to an ASCII one.
        guard arn.utf8.allSatisfy({ $0 < 0x80 }),
            arn.wholeMatch(of: #/arn:aws:sts::[0-9]{12}:assumed-role/[A-Za-z0-9_+=,.@\-]{1,64}/[A-Za-z0-9_+=,.@\-]{2,64}/#) != nil else {
            throw Failure.operatorARN
        }
        let entries = records.split(separator: ",", omittingEmptySubsequences: false)
        let names = entries.compactMap { $0.wholeMatch(of: #/([a-z][a-z\-]{0,31})=[0-9a-f]{64}/#)?.1 }
        guard (1...8).contains(entries.count), names.count == entries.count, zip(names, names.dropFirst()).allSatisfy(<) else {
            throw Failure.records
        }
        self.arn = arn
        self.records = records
    }

    /// Without both options, for example on a deployment without AWS, the event names only the command.
    static func parse(arn: String?, records: String?) throws -> Self? {
        switch (arn, records) {
        case (nil, nil): nil
        case let (arn?, records?): try .init(arn: arn, records: records)
        default: throw Failure.incomplete
        }
    }
}
