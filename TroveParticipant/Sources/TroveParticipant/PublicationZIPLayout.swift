//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import zlib


/// Checks the ZIP records before the archive reader seeks to any entry-controlled offset.
struct PublicationZIPLayout {
    private typealias Failure = StudyBundleStore.StoreError

    struct Record {
        let path: String
        let isDirectory: Bool
        let deflateRange: Range<Int>?
        fileprivate let centralEnd: Int
        fileprivate let localRange: Range<Int>
    }

    private let bytes: Data
    private let directoryStart: Int
    private let end: Int
    private let count: Int

    init(bytes: Data, maximumEntries: Int) throws {
        let end = bytes.count - 22
        guard end >= 0 else { throw Failure.invalidArchive }

        let footer = bytes.suffix(22)
        let count = Self.field(in: bytes, at: end + 10, length: 2)
        let directorySize = Self.field(in: bytes, at: end + 12, length: 4)
        let directoryStart = Self.field(in: bytes, at: end + 16, length: 4)
        guard footer.starts(with: [0x50, 0x4b, 0x05, 0x06]),
              Self.field(in: bytes, at: end + 4, length: 4) == 0,
              Self.field(in: bytes, at: end + 8, length: 2) == count,
              Self.field(in: bytes, at: end + 20, length: 2) == 0,
              (1...maximumEntries).contains(count),
              directoryStart + directorySize == end else {
            throw Failure.invalidArchive
        }
        // The reader also looks for a ZIP64 locator immediately before the end record.
        guard end < 20 || Self.field(in: bytes, at: end - 20, length: 4) != 0x07064b50 else {
            throw Failure.invalidArchive
        }
        self.bytes = bytes
        self.directoryStart = directoryStart
        self.end = end
        self.count = count
    }

    private static func field(in bytes: Data, at offset: Int, length: Int) -> Int {
        (0..<length).reduce(0) { $0 | (Int(bytes[bytes.startIndex + offset + $1]) << (8 * $1)) }
    }

    func records() throws -> [Record] {
        var records: [Record] = []
        var central = directoryStart
        for _ in 0..<count {
            let record = try entry(at: central)
            records.append(record)
            central = record.centralEnd
        }
        guard central == end else { throw Failure.invalidArchive }

        // Require each local record to occupy its own complete range before the central directory.
        var nextLocal = 0
        for record in records.sorted(by: { $0.localRange.lowerBound < $1.localRange.lowerBound }) {
            guard record.localRange.lowerBound == nextLocal else { throw Failure.invalidArchive }
            nextLocal = record.localRange.upperBound
        }
        guard nextLocal == directoryStart else { throw Failure.invalidArchive }
        return records
    }

    private func entry(at central: Int) throws -> Record {
        let centralName = central + 46
        guard centralName <= end, field(at: central, length: 4) == 0x02014b50 else {
            throw Failure.invalidArchive
        }
        let nameLength = field(at: central + 28)
        let nameEnd = centralName + nameLength
        let flags = field(at: central + 8)
        let method = field(at: central + 10)
        // Publications use stored or deflated entries with sizes in the headers.
        // The writer needs no ZIP64 fields, data descriptors, per-entry comments, or encryption.
        guard (1...1_024).contains(nameLength), nameEnd <= end,
              field(at: central + 30, length: 4) == 0, field(at: central + 34) == 0,
              flags == 0 || flags == 0x0800, method == 0 || method == 8 else {
            throw Failure.invalidArchive
        }
        let nameBytes = slice(centralName..<nameEnd)
        guard flags != 0 || nameBytes.allSatisfy({ $0 < 0x80 }),
              let path = String(bytes: nameBytes, encoding: .utf8) else {
            throw Failure.invalidArchive
        }
        let isDirectory = try directoryType(at: central, path: path)
        let extractionVersion = field(at: central + 6)
        guard extractionVersion == 20 || (extractionVersion == 10 && method == 0 && !isDirectory) else {
            throw Failure.invalidArchive
        }
        let compressed = field(at: central + 20, length: 4)
        let expanded = field(at: central + 24, length: 4)
        guard expanded < Int(UInt32.max), method == 0 ? compressed == expanded : compressed > 0 else {
            throw Failure.invalidArchive
        }
        let local = field(at: central + 42, length: 4)
        let localName = local + 30
        let dataStart = localName + nameLength
        let dataEnd = dataStart + compressed
        guard dataEnd <= directoryStart, field(at: local, length: 4) == 0x04034b50,
              field(at: local + 4) == extractionVersion, field(at: local + 28) == 0,
              slice((local + 6)..<(local + 28)) == slice((central + 8)..<(central + 30)),
              slice(localName..<dataStart) == nameBytes else {
            throw Failure.invalidArchive
        }
        return Record(
            path: path,
            isDirectory: isDirectory,
            deflateRange: method == 8 ? dataStart..<dataEnd : nil,
            centralEnd: nameEnd,
            localRange: local..<dataEnd
        )
    }

    private func directoryType(at central: Int, path: String) throws -> Bool {
        let creatorSystem = field(at: central + 5, length: 1)
        let attributes = field(at: central + 38, length: 4)
        switch creatorSystem {
        case 3, 19: // UNIX and macOS
            // ZIPFoundation falls back to the path for unrecognized modes, including special files.
            switch (attributes >> 16) & 0xF000 {
            case 0: return path.hasSuffix("/")
            case 0x4000: return true
            case 0x8000: return false
            default: throw Failure.invalidArchive
            }
        case 0: // DOS
            guard attributes & 0xF000_0008 == 0 else { throw Failure.invalidArchive }
            return path.hasSuffix("/") || attributes & 0x10 != 0
        default:
            throw Failure.invalidArchive
        }
    }

    /// Inflate the exact raw stream and report its CRC. The consumer enforces the expanded-size budget.
    func inflate(_ range: Range<Int>, consume: (Data) throws -> Void) throws -> UInt32 {
        let start = range.lowerBound
        return try bytes.withUnsafeBytes { input in
            guard let source = input.bindMemory(to: UInt8.self).baseAddress else { throw Failure.invalidArchive }
            var stream = z_stream()
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw Failure.invalidArchive
            }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer(mutating: source.advanced(by: start))
            stream.avail_in = UInt32(range.count)

            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var checksum: uLong = 0
            while true {
                let capacity = buffer.count
                let status = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = UInt32(capacity)
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    checksum = crc32(checksum, output.baseAddress, UInt32(capacity) - stream.avail_out)
                    return status
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw Failure.invalidArchive }
                let length = capacity - Int(stream.avail_out)
                if length > 0 {
                    try consume(Data(buffer.prefix(length)))
                }
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0 else { throw Failure.invalidArchive }
                    return UInt32(checksum)
                }
            }
        }
    }

    private func field(at offset: Int, length: Int = 2) -> Int {
        Self.field(in: bytes, at: offset, length: length)
    }

    private func slice(_ range: Range<Int>) -> Data {
        bytes[(bytes.startIndex + range.lowerBound)..<(bytes.startIndex + range.upperBound)]
    }
}
