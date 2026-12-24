// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import ModelsR4


/// A repeatable sequence of projected entries. The ready index hashes the canonical
/// collection Bundle even when the archive stores its resources in separate partitions.
struct StudyExportProjection: Sendable {
    /// A final entry whose canonical bytes are written in bounded chunks instead of being held as one value.
    struct Streamed: Sendable {
        let address: String
        let type: ResourceType
        let id: String
        let write: @Sendable ((Data) throws -> Void) throws -> Void
    }

    let fields: [String: StudyProjectionJSON]
    let count: Int
    let entry: @Sendable (Int) throws -> StudyProjectionJSON
    var streamed: Streamed?

    init(
        fields: [String: StudyProjectionJSON],
        count: Int,
        streamed: Streamed? = nil,
        entry: @escaping @Sendable (Int) throws -> StudyProjectionJSON
    ) {
        self.fields = fields
        self.count = count
        self.streamed = streamed
        self.entry = entry
    }

    /// `visit` receives each in-memory entry. A streamed entry passes its chunks to `chunk`, then its byte count to `visitStreamed`.
    func write(
        maximumBytes: Int = .max,
        to writeBytes: (Data) throws -> Void,
        visit: (StudyProjectionJSON, Data) throws -> Void = { _, _ in },
        chunk: (Data) throws -> Void = { _ in },
        visitStreamed: (Streamed, Int) throws -> Void = { _, _ in }
    ) throws {
        var remaining = maximumBytes
        func emit(_ bytes: Data) throws {
            guard bytes.count <= remaining else { throw StudyProjectionJSON.Failure.outputTooLarge }
            try writeBytes(bytes)
            remaining -= bytes.count
        }
        try emit(Data("{".utf8))
        for (ordinal, key) in (Array(fields.keys) + ["entry"]).sorted().enumerated() {
            if ordinal > 0 { try emit(Data(",".utf8)) }
            try emit(JSONEncoder().encode(key))
            try emit(Data(":".utf8))
            if key == "entry" {
                try emit(Data("[".utf8))
                var separated = false
                for index in 0..<count {
                    try _Concurrency.Task.checkCancellation()
                    if separated { try emit(Data(",".utf8)) }
                    separated = true
                    let value = try entry(index)
                    let bytes = try value.encoded(maximumBytes: remaining)
                    try emit(bytes)
                    try visit(value, bytes)
                }
                if let streamed {
                    if separated { try emit(Data(",".utf8)) }
                    var byteCount = 0
                    try streamed.write { bytes in
                        try emit(bytes)
                        try chunk(bytes)
                        byteCount += bytes.count
                    }
                    try visitStreamed(streamed, byteCount)
                }
                try emit(Data("]".utf8))
            } else if let field = fields[key] {
                try emit(field.encoded(maximumBytes: remaining))
            }
        }
        try emit(Data("}".utf8))
    }

    func encoded(maximumBytes: Int) throws -> Data {
        var bytes = Data()
        try write(maximumBytes: maximumBytes, to: { bytes.append($0) })
        return bytes
    }
}
