// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


enum StudyExportTar {
    static let blockSize = 512
    private static let maximumUSTARSize: UInt64 = 0o77777777777

    private static let reservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "COM¹", "COM²", "COM³",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "LPT¹", "LPT²", "LPT³"
    ]

    static func isPortableComponent(_ name: String) -> Bool {
        // Bound the UTF-8 component in both its original and decomposed forms.
        let bytes = name.utf8.prefix(256)
        guard let last = bytes.last, bytes.count <= 255,
              last != UInt8(ascii: "."), last != UInt8(ascii: " "),
              name.decomposedStringWithCanonicalMapping.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || "<>:\"/\\|?*".unicodeScalars.contains($0) }) else {
            return false
        }

        // Windows device names remain reserved with an extension.
        let stem = name.utf8.prefix { $0 != UInt8(ascii: ".") }
        let deviceName = String(decoding: stem, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " "))
        return !reservedNames.contains(deviceName.uppercased())
    }

    static func headers(path: String, byteCount: UInt64) -> Data {
        let needsPath = path.utf8.count > 100 || !path.utf8.allSatisfy { $0 < 128 }
        let needsSize = byteCount > maximumUSTARSize
        var result = Data()
        if needsPath || needsSize {
            var attributes = Data()
            if needsPath {
                attributes.append(record(key: "path", value: path))
            }
            if needsSize {
                attributes.append(record(key: "size", value: String(byteCount)))
            }
            let size = UInt64(attributes.count)
            result.append(header(name: "PaxHeader", size: size, type: UInt8(ascii: "x")))
            result.append(attributes)
            result.append(Data(count: padding(for: size)))
        }

        // PAX overrides the corresponding fields of this regular-file header.
        result.append(header(name: needsPath ? "PaxFile" : path, size: needsSize ? 0 : byteCount, type: UInt8(ascii: "0")))
        return result
    }

    static func padding(for byteCount: UInt64) -> Int {
        (blockSize - Int(byteCount % UInt64(blockSize))) % blockSize
    }

    private static func record(key: String, value: String) -> Data {
        let field = " \(key)=\(value)\n"
        var length = field.utf8.count + 1
        while length != field.utf8.count + String(length).utf8.count {
            length = field.utf8.count + String(length).utf8.count
        }
        return Data("\(length)\(field)".utf8)
    }

    private static func header(name: String, size: UInt64, type: UInt8) -> Data {
        var bytes = Data(count: blockSize)
        bytes.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        bytes.replaceSubrange(100..<107, with: "0000644".utf8)
        bytes.replaceSubrange(108..<115, with: "0000000".utf8) // uid
        bytes.replaceSubrange(116..<123, with: "0000000".utf8) // gid
        bytes.replaceSubrange(124..<135, with: octal(size, width: 11).utf8)
        bytes.replaceSubrange(136..<147, with: "00000000000".utf8) // mtime
        bytes.replaceSubrange(148..<156, with: "        ".utf8)
        bytes[156] = type
        bytes.replaceSubrange(257..<263, with: "ustar\0".utf8)
        bytes.replaceSubrange(263..<265, with: "00".utf8)

        let checksum = bytes.reduce(0) { $0 + UInt64($1) }
        bytes.replaceSubrange(148..<156, with: "\(octal(checksum, width: 6))\0 ".utf8)
        return bytes
    }

    private static func octal(_ value: UInt64, width: Int) -> String {
        let digits = String(value, radix: 8)
        return String(repeating: "0", count: width - digits.count) + digits
    }
}
