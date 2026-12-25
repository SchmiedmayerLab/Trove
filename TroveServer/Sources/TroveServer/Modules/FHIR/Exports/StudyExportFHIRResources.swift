// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import ModelsR4


/// Describes already-authorized resources of one projected collection Bundle.
/// Relative references keep an archive link resolvable after its targets move to other files.
enum StudyExportFHIRResources {
    /// Private spool metadata for one canonical entry. References can target later entries.
    struct Entry: Codable, Sendable {
        let address: String
        let type: ResourceType
        let id: String
        let byteCount: Int

        var target: String { "\(type.rawValue)/\(id)" }

        init(_ entry: StudyProjectionJSON, byteCount: Int) throws {
            guard let address = entry["fullUrl"]?.string, let value = entry["resource"],
                  let name = value["resourceType"]?.string, let type = ResourceType(rawValue: name),
                  type.rawValue.utf8.elementsEqual(name.utf8), let id = value["id"]?.string else { throw FHIRValidationClient.invalid }
            try self.init(address: address, type: type, id: id, byteCount: byteCount)
        }

        /// The address must be non-empty and the id a FHIR id, so each target is a well-formed relative reference.
        /// The ASCII check comes first: `Character` comparison treats forms such as the Kelvin sign as their ASCII letter.
        init(address: String, type: ResourceType, id: String, byteCount: Int) throws {
            guard !address.isEmpty, id.utf8.allSatisfy({ $0 < 128 }), (try? RepositoryID(id)) != nil else {
                throw FHIRValidationClient.invalid
            }
            self.address = address
            self.type = type
            self.id = id
            self.byteCount = byteCount
        }

        /// A descriptor read back from the spool passes the same checks as a new one.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                address: container.decode(String.self, forKey: .address),
                type: container.decode(ResourceType.self, forKey: .type),
                id: container.decode(String.self, forKey: .id),
                byteCount: container.decode(Int.self, forKey: .byteCount)
            )
        }
    }
}
