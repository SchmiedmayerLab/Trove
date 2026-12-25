//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract


extension StudyPointExport {
    /// The outputs to project and the study enrollments that granted them. `granted` returns distinct enrollments.
    struct Associations: Sendable {
        let outputs: Set<String>
        let enrollments: Set<StudyEnrollment>
        let granted: @Sendable (String) -> [StudyEnrollment]
    }

    enum Derivation: Sendable {
        case entry(StudyProjectionJSON)
        case streamed(StudyExportProjection.Streamed)
    }

    /// Point entries whose Observations gain their study associations as each entry is written,
    /// so an event's association references exist only for the entry being written.
    struct Entries: Sendable {
        let addresses: [String]
        private let values: [StudyProjectionJSON]
        private let sources: [String?]
        private let granted: @Sendable (String) -> [StudyEnrollment]
        private let studies: [StudyEnrollment: String]

        var count: Int { values.count }

        init(_ point: StudyPointProjection.Result, associations: Associations, studies: [StudyEnrollment: String]) throws {
            guard let entries = point.document["entry"]?.array else { throw FHIRValidationClient.invalid }
            let original = Dictionary(uniqueKeysWithValues: point.entries.map { ($0.derivedFullURL, $0.originalFullURL) })
            var addresses: [String] = []
            var sources: [String?] = []
            for entry in entries {
                guard entry.object != nil, let address = entry["fullUrl"]?.string,
                      let source = original[address], let resource = entry["resource"], resource.object != nil else {
                    throw FHIRValidationClient.invalid
                }
                if resource["resourceType"]?.string == "Observation" {
                    guard associations.granted(source).contains(where: { studies[$0] != nil }) else { throw FHIRValidationClient.invalid }
                    sources.append(source)
                } else {
                    sources.append(nil)
                }
                addresses.append(address)
            }
            self.addresses = addresses
            self.values = entries
            self.sources = sources
            self.granted = associations.granted
            self.studies = studies
        }

        func entry(_ index: Int) throws -> StudyProjectionJSON {
            let entry = values[index]
            guard let source = sources[index] else {
                return entry
            }
            guard var members = entry.object, var resource = entry["resource"]?.object else { throw FHIRValidationClient.invalid }
            var extensions = resource["extension"]?.array ?? []
            for study in Set(granted(source).compactMap { studies[$0] }).sorted() {
                extensions.append(try .object([
                    "url": .string("http://hl7.org/fhir/StructureDefinition/workflow-researchStudy"),
                    "valueReference": reference(study)
                ]))
            }
            resource["extension"] = .array(extensions)
            members["resource"] = .object(resource)
            return .object(members)
        }
    }
}
