// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization


/// Each frame is an 8-byte big-endian length followed by that many bytes of JSON.
/// Length prefixes are untrusted on replay. Only sizes observed by the writer authorize a read.
final class StudyExportIndexSpool<Value: Codable>: Sendable {
    private let file: FileHandle
    private let sizes = Mutex((end: UInt64(0), largest: UInt64(0)))

    init(file: FileHandle) {
        self.file = file
    }

    convenience init() throws {
        try self.init(file: StudyExportArchiveContents.openSpool())
    }

    func append(_ value: Value) throws {
        let bytes = try JSONEncoder().encode(value)
        let length = UInt64(bytes.count)
        var header = length.bigEndian
        try file.write(contentsOf: withUnsafeBytes(of: &header) { Data($0) })
        try file.write(contentsOf: bytes)
        sizes.withLock {
            $0.end += UInt64(MemoryLayout<UInt64>.size) + length
            $0.largest = max($0.largest, length)
        }
    }

    func offset() throws -> UInt64 {
        try file.offset()
    }

    func rewind() throws -> UInt64 {
        let end = try file.seekToEnd()
        guard end == sizes.withLock({ $0.end }) else { throw ServerError.unexpectedError }
        try seek(to: 0)
        return end
    }

    func seek(to offset: UInt64) throws {
        try file.seek(toOffset: offset)
    }

    func next(through memberEnd: UInt64? = nil) throws -> Value? {
        let written = sizes.withLock { $0 }
        let end = memberEnd ?? written.end
        let start = try offset()
        guard start <= end, end <= written.end else { throw ServerError.unexpectedError }
        if start == end {
            return nil
        }
        let width = MemoryLayout<UInt64>.size
        guard end - start >= UInt64(width), let header = try file.read(upToCount: width), header.count == width else {
            throw ServerError.unexpectedError
        }
        let length = header.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard length > 0, length <= written.largest, length <= end - start - UInt64(width),
              let count = Int(exactly: length), let bytes = try file.read(upToCount: count), bytes.count == count else {
            throw ServerError.unexpectedError
        }
        return try JSONDecoder().decode(Value.self, from: bytes)
    }

    deinit {
        try? file.close()
    }
}
