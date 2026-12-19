// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import GroveQuestionnaireFHIR


/// Bounds the attribution accepted on new task responses. The pair rules and the official response profile still
/// validate the original bytes before they can be retained.
enum TaskResponseAttribution {
    static let writerContextURL = QuestionnaireWriterContext.canonicalURL.value?.url.absoluteString ?? ""
    private static let requiredStrings: Set<String> = ["applicationName", "applicationVersion"]
    private static let optionalStrings: Set<String> = [
        "applicationBuild", "hostModel", "hostOperatingSystemName", "hostOperatingSystemVersion", "hostOperatingSystemBuild"
    ]

    private static let invalidAttribution = ServerError(
        status: .unprocessableContent,
        title: "Invalid task response",
        detail: "The response attribution does not match the task subject or the supported writer context"
    )

    static func check(_ bytes: Data, requiresAuthor: Bool, subject: (system: String, value: String)) throws {
        guard var response = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              TaskResultEvidence.matchesSubject(response["subject"], subject: subject),
              response["performer"] == nil, response["party"] == nil,
              response["author"] != nil || !requiresAuthor,
              ["author", "source"].allSatisfy({ key in
                  response[key] == nil || TaskResultEvidence.matchesSubject(response[key], subject: subject)
              }) else {
            throw invalidAttribution
        }

        let extensions = response.removeValue(forKey: "extension")
        guard let root = (extensions ?? []) as? [[String: Any]], !hasWriterContext(in: response) else {
            throw invalidAttribution
        }
        let writers = root.filter(isWriterContext)
        guard writers.count <= 1, writers.allSatisfy(validWriterContext),
              !root.contains(where: { !isWriterContext($0) && hasWriterContext(in: $0) }) else {
            throw invalidAttribution
        }
    }

    /// Detects the writer extension under a response item, modifier extension, contained resource or other element.
    private static func hasWriterContext(in value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return ["extension", "modifierExtension"].contains { key in
                (object[key] as? [Any])?.contains(where: isWriterContext) == true
            } || object.values.contains(where: hasWriterContext)
        }
        return (value as? [Any])?.contains(where: hasWriterContext) == true
    }

    private static func isWriterContext(_ value: Any) -> Bool {
        (value as? [String: Any])?["url"] as? String == writerContextURL
    }

    /// Accepts the guide's complex extension as plain facts, with no nested extensions or identity-bearing references.
    static func validWriterContext(_ writer: [String: Any]) -> Bool {
        guard Set(writer.keys) == ["url", "extension"], let parts = writer["extension"] as? [[String: Any]] else {
            return false
        }

        var names: Set<String> = []
        for part in parts {
            guard let name = part["url"] as? String, names.insert(name).inserted else {
                return false
            }
            if name == "applicationIdentifier" {
                guard Set(part.keys) == ["url", "valueIdentifier"], let identifier = part["valueIdentifier"] as? [String: String],
                      Set(identifier.keys) == ["system", "value"], let system = identifier["system"], let value = identifier["value"],
                      (try? BusinessIdentifier(system: IdentifierSystem(system), value: value)) != nil else {
                    return false
                }
            } else {
                guard requiredStrings.contains(name) || optionalStrings.contains(name),
                      Set(part.keys) == ["url", "valueString"], let value = part["valueString"] as? String, !value.isEmpty else {
                    return false
                }
            }
        }
        return names.contains("applicationIdentifier") && requiredStrings.isSubset(of: names)
    }
}
