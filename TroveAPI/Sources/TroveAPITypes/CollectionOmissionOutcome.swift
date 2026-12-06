//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// A per-entry response, preserving the position of any result the client cannot interpret.
public enum CollectionOmissionOutcome: Codable, Hashable, Sendable {
    case retained(Components.Schemas.CollectionOmissionReceipt)
    case refused(Components.Schemas.ProblemDetails)
    case unconfirmed

    public init(from decoder: any Decoder) {
        if let receipt = try? Components.Schemas.CollectionOmissionReceipt(from: decoder) {
            self = .retained(receipt)
        } else if let problem = DeliveryProblem.batchDetails(from: decoder) {
            self = .refused(problem)
        } else {
            self = .unconfirmed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .retained(let receipt):
            try receipt.encode(to: encoder)
        case .refused(let problem):
            try problem.encode(to: encoder)
        case .unconfirmed:
            let context = EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "An unconfirmed omission cannot be sent.")
            throw EncodingError.invalidValue(self, context)
        }
    }
}
