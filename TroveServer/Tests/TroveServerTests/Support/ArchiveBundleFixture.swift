// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import ModelsR4
@testable import TroveServer


/// Materializes small reference bundles for archive parity assertions.
enum ArchiveBundleFixture {
    struct Resource {
        let type: ResourceType
        let id: String
        let bytes: Data
    }

    static func resources(in bytes: Data) async throws -> [Resource] {
        let bundle = try StudyProjectionJSON.readResult(bytes, enclosingLevels: 3)
        guard let entries = bundle["entry"]?.array else { throw FHIRValidationClient.invalid }
        let bytes = try entries.map { try $0.encoded() }
        let descriptors = try zip(entries, bytes).map { try StudyExportFHIRResources.Entry($0.0, byteCount: $0.1.count) }
        var references: [String: String] = [:]
        for descriptor in descriptors {
            guard references.updateValue(descriptor.target, forKey: descriptor.address) == nil else {
                throw FHIRValidationClient.invalid
            }
        }
        var resources: [Resource] = []
        for (bytes, descriptor) in zip(bytes, descriptors) {
            let line = try await StudyExportResourceWriterTests.line(descriptor, payload: bytes) { references[$0] }
            resources.append(Resource(type: descriptor.type, id: descriptor.id, bytes: line))
        }
        return resources
    }
}
