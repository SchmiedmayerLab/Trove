//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// A per-event response, preserving the position of any result the client cannot interpret.
public enum EventBatchOutcome: Codable, Hashable, Sendable {
    // swiftlint:disable:next identifier_name
    case EventReceipt(Components.Schemas.EventReceipt)
    // swiftlint:disable:next identifier_name
    case ProblemDetails(Components.Schemas.ProblemDetails)
    case unconfirmed

    public init(from decoder: any Decoder) {
        if let receipt = try? Components.Schemas.EventReceipt(from: decoder) {
            self = .EventReceipt(receipt)
        } else if let problem = DeliveryProblem.batchDetails(from: decoder) {
            self = .ProblemDetails(problem)
        } else {
            self = .unconfirmed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .EventReceipt(let receipt):
            try receipt.encode(to: encoder)
        case .ProblemDetails(let problem):
            try problem.encode(to: encoder)
        case .unconfirmed:
            let context = EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "An unconfirmed event result cannot be sent.")
            throw EncodingError.invalidValue(self, context)
        }
    }
}
