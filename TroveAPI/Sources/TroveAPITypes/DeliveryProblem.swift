//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

/// A delivery response keeps proof validation local to the endpoints that release queued work.
public struct DeliveryProblem: Codable, Hashable, Sendable {
    public let details: Components.Schemas.ProblemDetails

    public init(_ details: Components.Schemas.ProblemDetails) {
        self.details = details
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Components.Schemas.ProblemDetails.CodingKeys.self)
        // Optional generated properties normally treat null as absent. A closure needs
        // an unambiguous wire shape before those properties are decoded.
        if try fields.decode(Int.self, forKey: .status) == 410,
           fields.contains(.eventClosure) || fields.contains(.omissionClosure) || fields.contains(.transferClosure) {
            for key in fields.allKeys where try fields.decodeNil(forKey: key) {
                throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Unexpected null in a closure response.")
            }
        }
        details = try .init(from: decoder)
    }

    /// A readable 401 stops the whole batch even when its descriptive fields are malformed.
    static func batchDetails(from decoder: any Decoder) -> Components.Schemas.ProblemDetails? {
        if let problem = try? Self(from: decoder) {
            return problem.details
        }
        guard let fields = try? decoder.container(keyedBy: Components.Schemas.ProblemDetails.CodingKeys.self),
              (try? fields.decode(Int.self, forKey: .status)) == 401 else {
            return nil
        }
        return .init(title: "Unauthorized", status: 401)
    }

    public func encode(to encoder: any Encoder) throws {
        try details.encode(to: encoder)
    }
}


extension Components.Schemas.ProblemDetails {
    package enum ClosureProof: Equatable, Sendable {
        case event(String)
        case omission(String)
        case transfer(String)
    }

    /// Identifies a single binding only when the refusal contains no receipt fields.
    public var confirmedEventClosure: String? {
        guard case .event(let binding) = closureProof else {
            return nil
        }
        return binding
    }

    /// Identifies the exact transfer that no open study can receive.
    public var confirmedTransferClosure: String? {
        guard case .transfer(let binding) = closureProof else {
            return nil
        }
        return binding
    }

    package var closureProof: ClosureProof? {
        guard status == 410, !additionalProperties.value.keys.contains(where: {
            Components.Schemas.EventReceipt.CodingKeys(rawValue: $0) != nil
                || Components.Schemas.CollectionOmissionReceipt.CodingKeys(rawValue: $0) != nil
        }) else {
            return nil
        }
        switch (eventClosure, omissionClosure, transferClosure) {
        case (let binding?, nil, nil): return .event(binding)
        case (nil, let binding?, nil): return .omission(binding)
        case (nil, nil, let binding?): return .transfer(binding)
        default: return nil
        }
    }
}
