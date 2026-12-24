//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract


/// Assembles receiver-owned historical study context and derivation Provenance around a
/// filtered point graph. Inputs must come from the authorized, transaction-fenced grant read.
/// Neither this builder nor a study/grant identifier supplied to it establishes access.
enum StudyPointExport {
    struct Grant: Sendable {
        let id: UUID
        let outputFullURL: String
        let enrollment: StudyEnrollment
    }

    struct Context: Sendable {
        let subject: BusinessIdentifier
        let exportSystem: IdentifierSystem
        let grantSystem: IdentifierSystem
        let receiver: BusinessIdentifier
        let recordedAt: Date
        var enrollmentEndsAt: Date?
        var projectionIdentity: StudyProjectionIdentity?
        var filtersClinicalOutputs = false
    }

    struct Result: Sendable {
        let id: UUID
        let projection: StudyExportProjection
        var json: Data { get throws { try projection.encoded(maximumBytes: StudyExportLimits.standard.bundleBytes) } }
        let policy: String
        /// Internal mapping for the disclosure service; do not expose raw custody addresses as an access route.
        let sourceEntries: [StudyPointProjection.EntryLineage]
    }

    static let maximumEntries = 4096

    static let maximumGrantsPerEvent = 8_192

    static func build(
        _ event: ValidatedExchangeEvent,
        grants: [Grant],
        context: Context,
        receivesDeviceUnitIdentifiers: Bool,
        id: UUID = UUID(),
        recordingURLs: [String: String] = [:]
    ) throws -> Result {
        try reportingFailures {
            try validate(grants)
            let granted = Dictionary(grouping: grants, by: \.outputFullURL).mapValues { Array(Set($0.map(\.enrollment))) }
            let associations = Associations(
                outputs: Set(granted.keys), enrollments: Set(grants.map(\.enrollment))
            ) { granted[$0] ?? [] }
            return try build(
                event,
                associations: associations,
                context: context,
                receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers,
                derivation: { addresses, policies in
                    .entry(try derivation(addresses: addresses, grantIDs: grants.map(\.id).sorted(), context: context, policies: policies))
                },
                id: id,
                recordingURLs: recordingURLs
            )
        }
    }

    // Projects the outputs named by `associations`. Observation entries gain their study associations when written.
    // `derivation` receives the target addresses in entry order and the policies, and returns the final Provenance entry.
    static func build(
        _ event: ValidatedExchangeEvent,
        associations: Associations,
        context: Context,
        receivesDeviceUnitIdentifiers: Bool,
        derivation: ([String], [String]) throws -> Derivation,
        id: UUID = UUID(),
        recordingURLs: [String: String] = [:]
    ) throws -> Result {
        try reportingFailures {
            let enrollments = associations.enrollments
            guard let first = enrollments.first,
                  enrollments.allSatisfy({ $0.study == first.study && $0.enrollment == first.enrollment }),
                  CollectionMeasurementWindow.valid(context.recordedAt),
                  context.enrollmentEndsAt.map(CollectionMeasurementWindow.valid) ?? true else { throw FHIRValidationClient.invalid }
            let id = context.projectionIdentity?.derive("bundle") ?? id
            let point = try StudyPointProjection.project(
                event,
                outputs: associations.outputs,
                subject: context.subject,
                receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers,
                id: id,
                recordingURLs: recordingURLs,
                identity: context.projectionIdentity,
                filtersClinicalOutputs: context.filtersClinicalOutputs
            )
            let snapshots = try StudyExportContextSnapshots.build(enrollments: enrollments, context: context)
            let entries = try Entries(point, associations: associations, studies: snapshots.studies)
            let provenance = try derivation(
                entries.addresses + snapshots.addresses, policies(receivesDeviceUnitIdentifiers: receivesDeviceUnitIdentifiers)
            )
            return try result(point, context: context, entries: entries, snapshots: snapshots, provenance: provenance)
        }
    }

    private static func result(
        _ point: StudyPointProjection.Result,
        context: Context,
        entries: Entries,
        snapshots: StudyExportContextSnapshots,
        provenance: Derivation
    ) throws -> Result {
        let count = entries.count + snapshots.addresses.count
        guard var fields = point.document.object else { throw FHIRValidationClient.invalid }
        fields.removeValue(forKey: "entry")
        fields["identifier"] = try identifier(system: context.exportSystem.rawValue, value: point.id.uuidString.lowercased())
        fields["timestamp"] = try .string(timestamp(context.recordedAt))
        let projection: StudyExportProjection
        switch provenance {
        case .entry(let value):
            projection = StudyExportProjection(fields: fields, count: count + 1) { index in
                if index < entries.count {
                    return try entries.entry(index)
                }
                return index < count ? try snapshots.entry(index - entries.count) : value
            }
        case .streamed(let streamed):
            projection = StudyExportProjection(fields: fields, count: count, streamed: streamed) { index in
                try index < entries.count ? entries.entry(index) : snapshots.entry(index - entries.count)
            }
        }
        return .init(id: point.id, projection: projection, policy: point.policy, sourceEntries: point.entries)
    }

    static func policies(receivesDeviceUnitIdentifiers: Bool) -> [String] {
        ["urn:trove:" + StudyPointProjection.policy] + (receivesDeviceUnitIdentifiers ? [] : [StudyDeviceUnitDisclosure.withheldPolicy])
    }

    private static func reportingFailures<Value>(_ body: () throws -> Value) throws -> Value {
        do {
            return try body()
        } catch let error as StudyProjectionJSON.Failure {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ServerError.internalServerError("Study data export is unavailable")
        }
    }

    static func identifier(system: String, value: String) throws -> StudyProjectionJSON {
        try .object(["system": .string(system), "value": .string(value)])
    }

    static func reference(_ address: String) throws -> StudyProjectionJSON {
        try .object(["reference": .string(address)])
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func validate(_ grants: [Grant]) throws {
        guard grants.count <= maximumGrantsPerEvent else { throw StudyProjectionJSON.Failure.outputTooLarge }
        guard !grants.isEmpty, Set(grants.map(\.id)).count == grants.count else { throw FHIRValidationClient.invalid }
    }

    static func derivation(
        addresses: [String], grantIDs: [UUID], context: Context, policies: [String], taskSource: StudyProjectionJSON? = nil
    ) throws -> StudyProjectionJSON {
        let id = StudyProjectionIdentity.projected(context.projectionIdentity, name: "derivation").uuidString.lowercased()
        var resource = try derivationFields(id: id, context: context, policies: policies)
        resource["target"] = .array(try addresses.map(reference))
        var entities = try grantIDs.map { try source($0, system: context.grantSystem.rawValue) }
        if let taskSource { entities.append(taskSource) }
        resource["entity"] = .array(entities)
        return try .object(["fullUrl": .string("urn:uuid:" + id), "resource": .object(resource)])
    }

    static func source(_ id: UUID, system: String) throws -> StudyProjectionJSON {
        try .object([
            "role": .string("source"),
            "what": .object(["identifier": identifier(system: system, value: id.uuidString.lowercased())])
        ])
    }

    static func derivationFields(id: String, context: Context, policies: [String]) throws -> [String: StudyProjectionJSON] {
        let activity: StudyProjectionJSON = try .object([
            "system": .string("http://terminology.hl7.org/CodeSystem/iso-21089-lifecycle"), "code": .string("transform")
        ])
        let receiver: StudyProjectionJSON = try .object([
            "type": .string("Device"),
            "identifier": identifier(system: context.receiver.system.rawValue, value: context.receiver.value)
        ])
        return try [
            "resourceType": .string("Provenance"), "id": .string(id),
            "recorded": .string(timestamp(context.recordedAt)), "policy": .array(policies.map { try .string($0) }),
            "activity": .object(["coding": .array([activity])]),
            "agent": .array([.object(["who": receiver])])
        ]
    }
}
