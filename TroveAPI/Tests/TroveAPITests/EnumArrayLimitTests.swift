//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPITypes


/// An array of distinct values of an enumeration can hold each value once. Its `maxItems` in `openapi.yaml` must equal
/// the number of values, so that adding a value to the enumeration without raising the limit fails here instead of
/// describing valid responses as invalid.
struct EnumArrayLimitTests {
    /// Scalar values and sequences of a YAML document by key path, for the block and flow forms the contract uses:
    /// block mappings, block sequences indented below or at the indent of their key, flow sequences of scalars and
    /// flow mappings whose values are scalars or flow sequences of scalars.
    struct Contract {
        /// An array of distinct values: the path of its schema, its limit and its items' enumeration, if any.
        struct DistinctArray {
            let path: [String]
            let maxItems: String?
            /// The number of values, or nil when the items are not an enumeration.
            let values: Int?
            /// A reference to a schema the document does not define, which would otherwise be skipped silently.
            let unresolved: String?
        }

        static let shared: Self = {
            let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../openapi.yaml")
            // A missing contract leaves every lookup empty, which the tests report.
            return Self(text: (try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }()

        var scalars: [[String]: String] = [:]
        var sequences: [[String]: [String]] = [:]

        var distinctArrays: [DistinctArray] {
            scalars.compactMap { path, value in
                guard path.last == "uniqueItems", value == "true" else {
                    return nil
                }
                let array = Array(path.dropLast())
                let items = array + ["items"]
                let maxItems = scalars[array + ["maxItems"]]
                if let values = sequences[items + ["enum"]] {
                    return DistinctArray(path: array, maxItems: maxItems, values: values.count, unresolved: nil)
                }
                let prefix = "#/components/schemas/"
                guard let reference = scalars[items + ["$ref"]], reference.hasPrefix(prefix) else {
                    return DistinctArray(path: array, maxItems: maxItems, values: nil, unresolved: nil)
                }
                let name = String(reference.dropFirst(prefix.count))
                guard isSchema(name) else {
                    return DistinctArray(path: array, maxItems: maxItems, values: nil, unresolved: reference)
                }
                let values = sequences[["components", "schemas", name, "enum"]]
                return DistinctArray(path: array, maxItems: maxItems, values: values?.count, unresolved: nil)
            }
        }

        init(text: String) {
            var stack: [(indent: Int, key: String)] = []
            // The key whose value is on the following lines, which may be a sequence at the key's own indent.
            var open: (indent: Int, path: [String])?
            for line in text.split(separator: "\n") {
                let content = line.drop { $0 == " " }
                guard !content.isEmpty, !content.hasPrefix("#") else { continue }
                let indent = line.count - content.count
                if content.hasPrefix("- ") {
                    let item = Self.unquoted(content.dropFirst(2))
                    if let key = open, key.indent == indent {
                        sequences[key.path, default: []].append(item)
                        continue
                    }
                    while let last = stack.last, last.indent >= indent { stack.removeLast() }
                    sequences[stack.map(\.key), default: []].append(item)
                    continue
                }
                guard let colon = content.firstIndex(of: ":") else { continue }
                let key = Self.unquoted(content[..<colon])
                guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_-.$/{}".contains($0) }) else { continue }
                while let last = stack.last, last.indent >= indent { stack.removeLast() }
                stack.append((indent, key))
                let path = stack.map(\.key)
                let value = content[content.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                open = value.isEmpty ? (indent, path) : nil
                record(value, at: path)
            }
        }

        /// Splits a flow collection's content at the commas outside nested brackets.
        private static func split(_ text: Substring) -> [Substring] {
            var parts: [Substring] = []
            var depth = 0
            var start = text.startIndex
            for index in text.indices {
                switch text[index] {
                case "[", "{": depth += 1
                case "]", "}": depth -= 1
                case "," where depth == 0:
                    parts.append(text[start..<index])
                    start = text.index(after: index)
                default: break
                }
            }
            parts.append(text[start...])
            return parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }

        private static func unquoted(_ text: some StringProtocol) -> String {
            text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        }

        private mutating func record(_ value: String, at path: [String]) {
            if value.hasPrefix("["), value.hasSuffix("]") {
                sequences[path] = Self.split(value.dropFirst().dropLast()).map { Self.unquoted($0) }
            } else if value.hasPrefix("{"), value.hasSuffix("}") {
                for pair in Self.split(value.dropFirst().dropLast()) {
                    let parts = pair.split(separator: ":", maxSplits: 1)
                    if parts.count == 2 { record(Self.unquoted(parts[1]), at: path + [Self.unquoted(parts[0])]) }
                }
            } else if !value.isEmpty {
                scalars[path] = Self.unquoted(value)
            }
        }

        private func isSchema(_ name: String) -> Bool {
            let prefix = ["components", "schemas", name]
            return scalars.keys.contains { $0.starts(with: prefix) } || sequences.keys.contains { $0.starts(with: prefix) }
        }
    }

    @Test
    func everyArrayOfDistinctEnumerationValuesHoldsEachValue() {
        let arrays = Contract.shared.distinctArrays
        #expect(arrays.contains { $0.values != nil })
        for array in arrays {
            let name = array.path.joined(separator: ".")
            #expect(array.unresolved == nil, "\(name) names a schema the contract does not define")
            if let values = array.values {
                #expect(array.maxItems == String(values), "\(name)")
            }
        }
    }

    @Test
    func aStudyListItemHoldsEveryStudyGrant() {
        let path = ["components", "schemas", "StudyListItem", "properties", "grants"]
        #expect(Contract.shared.scalars[path + ["maxItems"]] == String(Components.Schemas.StudyGrant.allCases.count))
    }

    /// The reader finds enumerations in every form the check relies on, so none is skipped as a non-enumeration.
    @Test
    func readsEnumerationsInEveryForm() {
        let contract = Contract(text: """
            components:
              schemas:
                Kind:
                  type: string
                  enum:
                  - first
                  - second
                Holder:
                  properties:
                    referenced:
                      type: array
                      maxItems: 2
                      uniqueItems: true
                      items:
                        $ref: '#/components/schemas/Kind'
                    block:
                      type: array
                      uniqueItems: true
                      maxItems: 3
                      items:
                        type: string
                        enum:
                          - a
                          - b
                          - c
                    flow:
                      type: array
                      uniqueItems: true
                      maxItems: 2
                      items: {type: string, enum: [x, y]}
                    missing:
                      type: array
                      uniqueItems: true
                      items: {$ref: '#/components/schemas/Missing'}
            """)
        let arrays = Dictionary(uniqueKeysWithValues: contract.distinctArrays.map { ($0.path.last ?? "", $0) })
        #expect(arrays["referenced"]?.values == 2)
        #expect(arrays["block"]?.values == 3)
        #expect(arrays["flow"]?.values == 2)
        #expect(arrays["missing"]?.unresolved == "#/components/schemas/Missing")
    }
}
