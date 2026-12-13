//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract


/// Derived FHIR views of the admitted point capability. The caller supplies exact authorized
/// outputs and a server-resolved study subject; this pure transform grants no read authority.
/// Original custody bytes, producer identities and consent history are never rewritten.
enum StudyPointProjection {
    struct EntryLineage: Sendable {
        let originalFullURL: String
        let derivedFullURL: String
        let sourceProfiles: [String]
    }

    struct Result: Sendable {
        let id: UUID
        var json: Data { get throws { try document.encoded() } }
        let document: StudyProjectionJSON
        let sourceRecord: BusinessIdentifier
        let sourceVersion: BusinessIdentifier
        let entries: [EntryLineage]
        var policy: String { StudyPointProjection.policy }
    }

    /// This policy is part of the result's interpretation, not a producer conformance claim.
    static let policy = "study-point-view-v1"

    static func project(
        _ event: ValidatedExchangeEvent,
        outputs: Set<String>,
        subject: BusinessIdentifier,
        receivesDeviceUnitIdentifiers: Bool,
        id: UUID = UUID(),
        recordingURLs: [String: String] = [:],
        identity: StudyProjectionIdentity? = nil,
        filtersClinicalOutputs: Bool = false
    ) throws -> Result {
        do {
            let record = try ExchangeRecord(validating: event.rawBytes)
            // The persisted event already passed the official validator. Recheck the local
            // receiver capability against its bytes; never trust a caller-supplied node list.
            let receiptBacked = event.frozenTaskLineage != nil
            let point = try retainedProjection(event, record: record, task: filtersClinicalOutputs && recordingURLs.isEmpty, archive: identity != nil)
            guard record.kind == .active, !outputs.isEmpty, Set(recordingURLs.keys).isSubset(of: outputs),
                  outputs.isSubset(of: Set(point.outputs.map(\.fullURL))) else { throw FHIRValidationClient.invalid }
            // Scoped disclosure may subset an already accepted event. Custody validation and
            // grant completeness still apply to the original event before any output is eligible.
            if !filtersClinicalOutputs {
                try ClinicalGrantStore.requireCompleteSelection(outputs, outputs: point.collectionOutputs)
            }
            let transform = StudyPointResourceProjection(
                resources: try index(StudyProjectionJSON.read(record)),
                subject: subject,
                outputs: outputs,
                recordingURLs: recordingURLs,
                receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers,
                filtersClinicalOutputs: filtersClinicalOutputs,
                withholdsTaskWriter: receiptBacked
            )
            // Task disclosures use receiver provenance. Producer provenance and its writer devices remain in custody.
            let selected = try closure(outputs: outputs, provenance: receiptBacked ? nil : record.version.fullURL, transform: transform)
            guard !receiptBacked || Set(selected.keys) == outputs else { throw FHIRValidationClient.invalid }
            let addresses = selected.keys.map { (original: $0, derived: StudyProjectionIdentity.entryURL(identity: identity, originalAddress: $0)) }
            // Frozen entry positions must not follow custody addresses across captures.
            let ordered = addresses.sorted { identity == nil ? $0.original < $1.original : $0.derived < $1.derived }
            let mapping = Dictionary(uniqueKeysWithValues: addresses)
            let link = event.frozenTaskLineage?.responseReference
            let entries = try ordered.map { try entry(original: $0.original, derived: $0.derived, from: selected, mapping: mapping, link: link) }
            let bundle: StudyProjectionJSON = try .object([
                "resourceType": .string("Bundle"), "id": .string(id.uuidString.lowercased()), "type": .string("collection"),
                "meta": .object(["tag": .array([StudyPointResourceProjection.subsetTag])]),
                "entry": .array(entries)
            ])
            let lineage = ordered.map { original, derived in
                EntryLineage(
                    originalFullURL: original,
                    derivedFullURL: derived,
                    sourceProfiles: transform.resources[original]?["meta"]?["profile"]?.array?.compactMap(\.string) ?? []
                )
            }
            return .init(
                id: id,
                document: bundle,
                sourceRecord: record.sourceRecord,
                sourceVersion: record.version.identifier.identifier,
                entries: lineage
            )
        } catch let error as StudyProjectionJSON.Failure {
            throw error
        } catch {
            // Decoder errors can contain retained values. A projection failure releases no partial record.
            throw ServerError.internalServerError("Study data projection is unavailable")
        }
    }

    private static func retainedProjection(
        _ event: ValidatedExchangeEvent, record: ExchangeRecord, task: Bool, archive: Bool
    ) throws -> ValidatedExchangeEvent {
        if let lineage = event.frozenTaskLineage {
            guard task, archive || lineage.responseReference == nil else { throw FHIRValidationClient.invalid }
            return try FHIRPointProjection.project(frozen: event.rawBytes, lineage: lineage)
        }
        return try FHIRPointProjection.project(
            validatedBytes: record.json, validatorIdentity: event.validatorIdentity, recordings: event.recordings
        )
    }

    private static func index(_ document: StudyProjectionJSON) throws -> [String: StudyProjectionJSON] {
        guard let entries = document["entry"]?.array else { throw FHIRValidationClient.invalid }
        var resources: [String: StudyProjectionJSON] = [:]
        for entry in entries {
            guard let address = entry["fullUrl"]?.string, let resource = entry["resource"],
                  resources.updateValue(resource, forKey: address) == nil else { throw FHIRValidationClient.invalid }
        }
        return resources
    }

    private static func closure(
        outputs: Set<String>, provenance: String?, transform: StudyPointResourceProjection
    ) throws -> [String: StudyProjectionJSON] {
        var pending = Array(outputs)
        if let provenance { pending.append(provenance) }
        var selected: [String: StudyProjectionJSON] = [:]
        while let address = pending.popLast() {
            guard selected[address] == nil else { continue }
            let projected = try transform.resource(at: address)
            guard address == provenance || outputs.contains(address) || projected["resourceType"]?.string == "Device" else {
                throw FHIRValidationClient.invalid
            }
            selected[address] = projected
            pending.append(contentsOf: try references(in: projected))
        }
        return selected
    }

    private static func entry(
        original: String, derived: String, from resources: [String: StudyProjectionJSON], mapping: [String: String], link: String?
    ) throws -> StudyProjectionJSON {
        guard let resource = resources[original], var members = try remap(resource, using: mapping).object else {
            throw FHIRValidationClient.invalid
        }
        // This target is in the task partition, outside the clinical record's address remapping.
        try FrozenTaskObservationLineage.link(link, in: &members)
        members["id"] = try .string(String(derived.dropFirst("urn:uuid:".count)))
        // No original Grove entry key is attached to a derived representation.
        return try .object(["fullUrl": .string(derived), "resource": .object(members)])
    }
}


extension StudyPointProjection {
    private static func references(in value: StudyProjectionJSON) throws -> Set<String> {
        switch value {
        case .scalar: return []
        case .array(let elements):
            return try elements.reduce(into: Set<String>()) { $0.formUnion(try references(in: $1)) }
        case .object(let members):
            var result: Set<String> = []
            for (key, child) in members {
                if key == "reference" {
                    guard let address = child.string else { throw FHIRValidationClient.invalid }
                    result.insert(address)
                } else {
                    result.formUnion(try references(in: child))
                }
            }
            return result
        }
    }

    private static func remap(_ value: StudyProjectionJSON, using mapping: [String: String]) throws -> StudyProjectionJSON {
        switch value {
        case .scalar: return value
        case .array(let elements): return try .array(elements.map { try remap($0, using: mapping) })
        case .object(let members):
            var result: [String: StudyProjectionJSON] = [:]
            for (key, child) in members {
                if key == "reference" {
                    guard let address = child.string, let replacement = mapping[address] else { throw FHIRValidationClient.invalid }
                    result[key] = try .string(replacement)
                } else {
                    result[key] = try remap(child, using: mapping)
                }
            }
            return .object(result)
        }
    }
}
