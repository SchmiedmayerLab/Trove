// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Checks the generated provider envelope without making its contents available to logs or errors.
enum HostedAuthoringWireRequest {
    private enum EnvelopeKey: String, CodingKey, CaseIterable {
        // The fixed Trove schemas do not configure a Responses text format.
        case model, input, store, tools, instructions, stream, temperature, reasoning
        case maxOutputTokens = "max_output_tokens"
        case previousResponseId = "previous_response_id"
        case topP = "top_p"
    }

    private struct Reasoning: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case summary
        }

        let summary: String?
    }

    private struct CheckEnvelope: Decodable {
        let store: Bool

        init(from decoder: any Decoder) throws {
            try InferenceJSON.requireMembers(EnvelopeKey.self, in: decoder)
            let envelope = try decoder.container(keyedBy: EnvelopeKey.self)
            store = try envelope.decode(Bool.self, forKey: .store)
            _ = try envelope.decodeIfPresent([Message].self, forKey: .input)
            _ = try envelope.decodeIfPresent(String.self, forKey: .model)
            _ = try envelope.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
            try HostedAuthoringWireRequest.validateOptions(in: envelope)
        }
    }

    private struct Content: Decodable {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case type, text, filename
            case fileData = "file_data"
            case fileId = "file_id"
            case fileUrl = "file_url"
        }

        let type: String
        let filename: String?
        let fileData: String?
        let fileId: String?
        let fileUrl: String?

        init(from decoder: any Decoder) throws {
            try InferenceJSON.requireMembers(CodingKeys.self, in: decoder)
            let part = try decoder.container(keyedBy: CodingKeys.self)
            type = try part.decode(String.self, forKey: .type)
            switch type {
            case "input_text":
                _ = try part.decode(String.self, forKey: .text)
                guard !part.contains(.filename), !part.contains(.fileData), !part.contains(.fileId), !part.contains(.fileUrl) else {
                    throw HostedAuthoringDispatchGate.Refusal.unavailable
                }
            case "input_file":
                guard !part.contains(.text) else { throw HostedAuthoringDispatchGate.Refusal.unavailable }
            default:
                throw HostedAuthoringDispatchGate.Refusal.unavailable
            }
            filename = try part.decodeIfPresent(String.self, forKey: .filename)
            fileData = try part.decodeIfPresent(String.self, forKey: .fileData)
            fileId = try part.decodeIfPresent(String.self, forKey: .fileId)
            fileUrl = try part.decodeIfPresent(String.self, forKey: .fileUrl)
        }
    }

    private struct Message: Decodable {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case type, role, content
        }

        let content: [Content]

        init(from decoder: any Decoder) throws {
            try InferenceJSON.requireMembers(CodingKeys.self, in: decoder)
            let message = try decoder.container(keyedBy: CodingKeys.self)
            _ = try message.decodeIfPresent(String.self, forKey: .type)
            _ = try message.decodeIfPresent(String.self, forKey: .role)
            if (try? message.decode(String.self, forKey: .content)) != nil {
                // Grove encodes a plain passage as text. Only structured parts can carry files.
                content = []
            } else {
                content = try message.decode([Content].self, forKey: .content)
            }
        }
    }

    private struct Tools: Decodable {
        let isEmpty: Bool

        init(from decoder: any Decoder) throws {
            isEmpty = try decoder.unkeyedContainer().isAtEnd
        }
    }

    private struct Envelope: Decodable {
        let model: String
        let input: [Message]
        let maxOutputTokens: Int
        let store: Bool

        init(from decoder: any Decoder) throws {
            try InferenceJSON.requireMembers(EnvelopeKey.self, in: decoder)
            let envelope = try decoder.container(keyedBy: EnvelopeKey.self)
            model = try envelope.decode(String.self, forKey: .model)
            input = try envelope.decode([Message].self, forKey: .input)
            maxOutputTokens = try envelope.decode(Int.self, forKey: .maxOutputTokens)
            store = try envelope.decode(Bool.self, forKey: .store)
            try HostedAuthoringWireRequest.validateOptions(in: envelope)
        }
    }

    private static func validateOptions(in envelope: KeyedDecodingContainer<EnvelopeKey>) throws {
        _ = try envelope.decodeIfPresent(InferenceJSON.Object<Reasoning>.self, forKey: .reasoning)
        _ = try envelope.decodeIfPresent(String.self, forKey: .instructions)
        _ = try envelope.decodeIfPresent(Bool.self, forKey: .stream)
        _ = try envelope.decodeIfPresent(Double.self, forKey: .temperature)
        _ = try envelope.decodeIfPresent(Double.self, forKey: .topP)
        guard try envelope.decodeIfPresent(String.self, forKey: .previousResponseId) == nil,
              try envelope.decodeIfPresent(Tools.self, forKey: .tools)?.isEmpty ?? true else {
            throw HostedAuthoringDispatchGate.Refusal.unavailable
        }
    }

    static func validateCheckStorage(_ bytes: Data) throws {
        let envelope = try decode(CheckEnvelope.self, from: bytes)
        guard !envelope.store else { throw HostedAuthoringDispatchGate.Refusal.unavailable }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from bytes: Data) throws -> Value {
        do {
            return try InferenceJSON.decode(type, from: bytes)
        } catch {
            throw HostedAuthoringDispatchGate.Refusal.unavailable
        }
    }

    static func validate(_ bytes: Data, claim: StudyService.HostedAuthoringClaim) throws {
        let document = HostedAuthoringInference.Document(bytes: claim.source, format: claim.format)
        try validate(
            bytes,
            model: claim.route.model,
            outputTokens: claim.route.budget.outputTokens,
            document: document
        )
    }

    static func validate(_ bytes: Data, model: String, outputTokens: Int, document: HostedAuthoringInference.Document) throws {
        let envelope = try decode(Envelope.self, from: bytes)
        guard envelope.model.utf8.elementsEqual(model.utf8), envelope.maxOutputTokens == outputTokens,
              !envelope.store else {
            throw HostedAuthoringDispatchGate.Refusal.unavailable
        }
        let content = envelope.input.flatMap(\.content)
        let files = content.filter { $0.type == "input_file" }
        guard content.allSatisfy({ $0.type == "input_text" || $0.type == "input_file" }), files.count == 1, let file = files.first,
              file.filename == document.filename, file.fileId == nil, file.fileUrl == nil,
              let dataURL = file.fileData, dataURL.utf8.elementsEqual("data:\(document.mediaType);base64,\(document.bytes.base64EncodedString())".utf8) else {
            throw HostedAuthoringDispatchGate.Refusal.unavailable
        }
    }
}
