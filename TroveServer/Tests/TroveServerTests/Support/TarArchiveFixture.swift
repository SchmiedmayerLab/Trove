// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing


enum TarArchiveFixture {
    struct ExtractedArchive: Decodable {
        struct Entry: Decodable {
            let path: String
            let bytes: Data
            let byteCount: UInt64
            let sha256: String
        }

        let sha256: String
        let entries: [Entry]
    }

    static func extract(_ bytes: Data) throws -> ExtractedArchive {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", "-I", "-c",
            """
            import base64, hashlib, io, json, sys, tarfile

            archive_bytes = sys.stdin.buffer.read()
            entries = []
            with tarfile.open(fileobj=io.BytesIO(archive_bytes), mode="r:") as archive:
                for member in archive:
                    assert member.isfile()
                    body = archive.extractfile(member).read()
                    entries.append(dict(path=member.name, bytes=base64.b64encode(body).decode("ascii"), byteCount=member.size,
                                        sha256=hashlib.sha256(body).hexdigest()))
            print(json.dumps(dict(sha256=hashlib.sha256(archive_bytes).hexdigest(), entries=entries)))
            """
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let result = try #require(try output.fileHandleForReading.readToEnd())
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try JSONDecoder().decode(ExtractedArchive.self, from: result)
    }
}
