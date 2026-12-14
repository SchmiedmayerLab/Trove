// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// Copies the resource of one spooled canonical entry in bounded chunks and replaces only the string value of each
/// `reference` member that names an entry of the same record. The spool holds compact JSON that this server encoded
/// with sorted keys, so every other byte is copied unchanged and the line equals the re-encoded resource.
struct StudyExportResourceWriter {
    private struct Frame {
        let isObject: Bool
        var expectsKey: Bool
        var key: String?
    }

    private static let maximumBufferedString = 64 * 1_024
    private static let flushBytes = 64 * 1_024

    private let descriptor: StudyExportFHIRResources.Entry
    private var frames: [Frame] = []
    private var inString = false
    private var escaped = false
    private var buffering = false
    private var buffered: [UInt8] = []
    private var stringIsKey = false
    private var started = false
    /// The last byte outside a string, which decides whether a separator or closing bracket may follow.
    private var previous: UInt8 = 0
    private var emitting = false
    private var resourceDone = false
    private var fullURL: String?
    private var resourceType: String?
    private var resourceID: String?
    private var output: [UInt8] = []
    private(set) var written = 0

    private init(_ descriptor: StudyExportFHIRResources.Entry) {
        self.descriptor = descriptor
    }

    /// Reads the descriptor's payload from the file's current offset and returns the resource line's byte count.
    static func write(
        _ descriptor: StudyExportFHIRResources.Entry,
        from file: FileHandle,
        readSize: Int = StudyExportArchiveWriter.chunkSize,
        target: (String) async throws -> String?,
        to sink: (Data) async throws -> Void
    ) async throws -> Int {
        var writer = Self(descriptor)
        var remaining = descriptor.byteCount
        guard remaining > 0 else { throw ServerError.unexpectedError }
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: min(remaining, readSize)), !chunk.isEmpty else {
                throw ServerError.unexpectedError
            }
            remaining -= chunk.count
            try await writer.consume([UInt8](chunk), target: target, sink: sink)
        }
        try await writer.finish(sink: sink)
        return writer.written
    }

    /// A string without escapes is its UTF-8 content between the quotes, so only escaped strings need the decoder.
    private static func decoded(_ bytes: [UInt8]) throws -> String {
        guard bytes.count >= 2, !bytes.contains(UInt8(ascii: "\\")) else {
            return try JSONDecoder().decode(String.self, from: Data(bytes))
        }
        // Like the decoder, refuse raw control characters and invalid UTF-8.
        guard !bytes.contains(where: { $0 < 0x20 }), let value = String(validating: bytes[1..<(bytes.count - 1)], as: UTF8.self) else {
            throw FHIRValidationClient.invalid
        }
        return value
    }

    private mutating func consume(
        _ bytes: [UInt8], target: (String) async throws -> String?, sink: (Data) async throws -> Void
    ) async throws {
        for byte in bytes {
            if inString {
                if try string(byte) {
                    try await finishString(buffered, target: target)
                    buffered.removeAll(keepingCapacity: true)
                }
            } else {
                try structural(byte)
            }
            if output.count >= Self.flushBytes { try await flush(sink) }
        }
    }

    /// Returns true when a kept string ends.
    private mutating func string(_ byte: UInt8) throws -> Bool {
        if buffering {
            buffered.append(byte)
            if buffered.count > Self.maximumBufferedString {
                // No entry address is this long, so an oversized reference is copied unchanged.
                guard !stringIsKey, emitting, frames.last?.key == "reference" else { throw ServerError.unexpectedError }
                output.append(contentsOf: buffered)
                buffered.removeAll(keepingCapacity: true)
                buffering = false
            }
        } else if emitting {
            output.append(byte)
        }
        if escaped {
            escaped = false
        } else if byte == UInt8(ascii: "\\") {
            escaped = true
        } else if byte == UInt8(ascii: "\"") {
            inString = false
            previous = byte
            if buffering {
                buffering = false
                return true
            }
        }
        return false
    }

    private mutating func structural(_ byte: UInt8) throws {
        guard !resourceDone || !frames.isEmpty else { throw FHIRValidationClient.invalid }
        let separator = [UInt8(ascii: ","), UInt8(ascii: ":"), UInt8(ascii: "{"), UInt8(ascii: "[")].contains(previous)
        if [UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), UInt8(ascii: ":")].contains(byte), separator,
           !(previous == UInt8(ascii: "{") && byte == UInt8(ascii: "}")), !(previous == UInt8(ascii: "[") && byte == UInt8(ascii: "]")) {
            throw FHIRValidationClient.invalid
        }
        defer { previous = byte }
        switch byte {
        case UInt8(ascii: "\""):
            try startString(byte)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            try open(byte)
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
            try close(byte)
        default:
            try separateOrCopy(byte)
        }
    }

    /// A comma in an object announces the next key. Other bytes outside strings are scalar tokens and colons.
    private mutating func separateOrCopy(_ byte: UInt8) throws {
        guard let top = frames.last else { throw FHIRValidationClient.invalid }
        if byte == UInt8(ascii: ","), top.isObject { frames[frames.count - 1].expectsKey = true }
        if emitting { output.append(byte) }
    }

    /// Keeps a key, the entry's address, a reference, and the resource's own type and ID until the string ends.
    private mutating func startString(_ byte: UInt8) throws {
        guard let top = frames.last else { throw FHIRValidationClient.invalid }
        inString = true
        stringIsKey = top.isObject && top.expectsKey
        let key = top.isObject && !stringIsKey ? top.key : nil
        let entryAddress = frames.count == 1 && key == "fullUrl"
        let resourceField = frames.count == 2 && (key == "id" || key == "resourceType")
        buffering = stringIsKey || entryAddress || (emitting && (key == "reference" || resourceField))
        if buffering {
            buffered = [byte]
        } else if emitting {
            output.append(byte)
        }
    }

    private mutating func open(_ byte: UInt8) throws {
        let isObject = byte == UInt8(ascii: "{")
        if frames.isEmpty {
            guard isObject, !started else { throw FHIRValidationClient.invalid }
            started = true
        }
        if isObject, frames.count == 1, frames[0].key == "resource", !frames[0].expectsKey, !resourceDone {
            emitting = true
        }
        frames.append(Frame(isObject: isObject, expectsKey: isObject))
        if emitting { output.append(byte) }
    }

    private mutating func close(_ byte: UInt8) throws {
        guard let top = frames.popLast(), top.isObject == (byte == UInt8(ascii: "}")) else { throw FHIRValidationClient.invalid }
        guard emitting else {
            return
        }
        output.append(byte)
        if frames.count == 1 {
            emitting = false
            resourceDone = true
        }
    }

    private mutating func finishString(_ bytes: [UInt8], target: (String) async throws -> String?) async throws {
        let value = try Self.decoded(bytes)
        if stringIsKey {
            frames[frames.count - 1].key = value
            frames[frames.count - 1].expectsKey = false
            if emitting { output.append(contentsOf: bytes) }
            return
        }
        switch frames.last?.key {
        case "fullUrl" where frames.count == 1:
            fullURL = value
        case "reference":
            if let reference = try await target(value) {
                output.append(contentsOf: try StudyProjectionJSON.string(reference).encoded(maximumBytes: .max))
            } else {
                output.append(contentsOf: bytes)
            }
        case "id":
            resourceID = value
            output.append(contentsOf: bytes)
        default:
            resourceType = value
            output.append(contentsOf: bytes)
        }
    }

    private mutating func finish(sink: (Data) async throws -> Void) async throws {
        guard frames.isEmpty, !inString, resourceDone, fullURL == descriptor.address,
              resourceType?.utf8.elementsEqual(descriptor.type.rawValue.utf8) == true,
              resourceID?.utf8.elementsEqual(descriptor.id.utf8) == true else { throw FHIRValidationClient.invalid }
        try await flush(sink)
    }

    private mutating func flush(_ sink: (Data) async throws -> Void) async throws {
        guard !output.isEmpty else {
            return
        }
        try await sink(Data(output))
        written += output.count
        output.removeAll(keepingCapacity: true)
    }
}
