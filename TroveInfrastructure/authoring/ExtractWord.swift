// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

#if canImport(FoundationXML)
// The Linux toolchain provides XMLParser in a separate module.
// swiftlint:disable:next no_blank_lines_after_imports
import FoundationXML
#endif
import Foundation


private struct Passage: Encodable {
    let location: String
    let text: String
}

private final class WordReader: NSObject, XMLParserDelegate {
    private let word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    private var paragraph = 0
    private var text: String?
    private var inText = false
    private var depth = 0
    var passages: [Passage] = []
    var valid = true

    func parser(
        _ parser: XMLParser,
        didStartElement name: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        depth += 1
        if depth > 64 || (depth == 1 && (namespaceURI != word || name != "document")) {
            reject(parser)
            return
        }
        guard namespaceURI == word else {
            return
        }
        switch name {
        case "p":
            paragraph += 1
            guard text == nil, paragraph <= 2048 else {
                reject(parser)
                return
            }
            text = ""
        case "t": inText = true
        case "tab": text?.append("\t")
        case "br", "cr": text?.append("\n")
        // Hidden text, revisions, fields, embedded content and automatic numbering need a manual reading.
        case "drawing", "object", "fldSimple", "instrText", "del", "ins", "altChunk", "numPr", "vanish", "specVanish", "webHidden",
             "moveFrom", "moveTo", "moveFromRangeStart", "moveFromRangeEnd", "moveToRangeStart", "moveToRangeEnd":
            reject(parser)
        default: break
        }
    }

    private func reject(_ parser: XMLParser) {
        valid = false
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText {
            text?.append(string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
        guard namespaceURI == word else {
            return
        }
        if name == "t" {
            inText = false
        }
        if name == "p", let value = text {
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                passages.append(Passage(location: "word/document.xml#p\(paragraph)", text: value))
            }
            text = nil
        }
    }
}

let data = FileHandle.standardInput.readDataToEndOfFile()
guard data.count <= 1_048_576, !data.contains(0), let xml = String(data: data, encoding: .utf8),
      !xml.contains("<!"), !xml.contains("<?xml-stylesheet") else { exit(65) }
private let reader = WordReader()
let parser = XMLParser(data: data)
parser.shouldProcessNamespaces = true
parser.shouldResolveExternalEntities = false
parser.delegate = reader
guard parser.parse(), reader.valid, !reader.passages.isEmpty,
      let output = try? JSONEncoder().encode(reader.passages), output.count <= 262_144 else { exit(65) }
FileHandle.standardOutput.write(output)
