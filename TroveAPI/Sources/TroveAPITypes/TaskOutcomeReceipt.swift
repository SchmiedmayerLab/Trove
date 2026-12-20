// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

/// A receipt must identify exactly one terminal outcome, even when its fields are extensible.
@frozen
public enum TaskOutcomeReceipt: Codable, Hashable, Sendable {
    // swiftlint:disable:next identifier_name
    case TaskCompletionReceipt(Components.Schemas.TaskCompletionReceipt)
    // swiftlint:disable:next identifier_name
    case TaskFailureReceipt(Components.Schemas.TaskFailureReceipt)

    public init(from decoder: any Decoder) throws {
        let completion = try? Components.Schemas.TaskCompletionReceipt(from: decoder)
        let failure = try? Components.Schemas.TaskFailureReceipt(from: decoder)
        switch (completion, failure) {
        case let (receipt?, nil):
            self = .TaskCompletionReceipt(receipt)
        case let (nil, receipt?):
            self = .TaskFailureReceipt(receipt)
        default:
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "Expected exactly one terminal task outcome."
            ))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .TaskCompletionReceipt(let receipt):
            try receipt.encode(to: encoder)
        case .TaskFailureReceipt(let receipt):
            try receipt.encode(to: encoder)
        }
    }
}
