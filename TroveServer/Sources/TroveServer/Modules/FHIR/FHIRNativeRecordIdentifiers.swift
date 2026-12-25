//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveSensorKitFHIR
import ModelsR4
import TroveAPITypes


/// Supported HealthKit and SensorKit native identifier evidence after complete IG validation.
/// The source owner separately checks the registered store namespace at admission.
enum FHIRNativeRecordIdentifiers {
    struct Output {
        var roles: [RoledIdentifier] = []
        var native: [ValidatedExchangeEvent.Identifier] = []
        var sleepSession: [ValidatedExchangeEvent.Identifier] = []
        var sync: [ValidatedExchangeEvent.Identifier] = []
    }

    /// The SensorKit source token of a sleep session.
    static let sleepSessionSourceToken = SensorKitCatalog.current.entries.first { $0.structuredContract == .sleepSession }?.sourceToken

    /// An output's Grove roles, its native UUID and its readable sync identifier, each at most once. A sync identifier
    /// travels only beside the native UUID, whose system it extends. `extensions` are the output's own, which must state
    /// the HealthKit source type and the writer-record version a sync identifier travels beside.
    ///
    /// A SensorKit sleep session's one governed identifier is either its `SRSleepSession.identifier` or the record's
    /// native UUID; only its system tells them apart, so it stays a separate sleep-session candidate for admission.
    static func output(_ identifiers: [Identifier], extensions: [Extension]) throws -> Output {
        var output = Output()
        var sync: [Identifier] = []
        for identifier in identifiers {
            if identifier.type?.coding?.contains(where: { $0.system == Canonicals.identifierRoleCodeSystem }) == true {
                output.roles.append(try RoledIdentifier(identifier))
            } else if FHIRSyncRecordIdentifier.isTyped(identifier) {
                sync.append(identifier)
            } else if try isSleepSession(extensions) {
                output.sleepSession.append(try nativeIdentifier(identifier, value: Components.Schemas.ParticipantSource.isSleepSessionIdentifier))
            } else {
                output.native.append(try nativeIdentifier(identifier))
            }
        }
        guard output.native.count + output.sleepSession.count <= 1, sync.count <= 1 else { throw FHIRValidationClient.invalid }
        output.sync = try sync.map { identifier in
            guard let native = output.native.first else { throw FHIRValidationClient.invalid }
            return try FHIRSyncRecordIdentifier.validated(identifier, native: native, roles: output.roles, extensions: extensions)
        }
        return output
    }

    static func retraction(in resources: [String: ResourceProxy]) throws -> [ValidatedExchangeEvent.Identifier] {
        var values: Set<ValidatedExchangeEvent.Identifier> = []
        for resource in resources.values {
            guard case .provenance(let provenance) = resource else { continue }
            for target in provenance.target {
                let extensions = (target.extension ?? []).filter { $0.url == Canonicals.retractionTargetNativeIdentifier }
                guard extensions.count <= 1 else { throw FHIRValidationClient.invalid }
                for value in extensions {
                    guard case .identifier(let identifier)? = value.value else { throw FHIRValidationClient.invalid }
                    values.insert(try nativeIdentifier(identifier))
                }
            }
        }
        guard values.count <= 1 else { throw FHIRValidationClient.invalid }
        return Array(values)
    }

    /// Whether every native identifier of a participant app's event is in a system its registered store owns. A sleep
    /// session names itself under the SensorKit store's sleep-session system; without that identifier, it may disclose
    /// the record's native UUID instead.
    static func areRegistered(in event: ValidatedExchangeEvent, to source: SourceBinding) throws -> Bool {
        let registered = try Components.Schemas.ParticipantSource(source)
        let nativeSystem = try registered.nativeRecordIdentifierSystem().rawValue
        let sleepSystem = source.repositoryKind == .sensorKit ? try registered.sleepSessionIdentifierSystem().rawValue : nil
        return event.nativeRecordIdentifiers.allSatisfy { $0.system == nativeSystem }
            && event.sleepSessionIdentifiers.allSatisfy { identifier in
                identifier.system == sleepSystem || (identifier.system == nativeSystem && isNativeRecordIdentifier(identifier.value))
            }
    }

    private static func isSleepSession(_ extensions: [Extension]) throws -> Bool {
        guard let source = try FHIRSourceTypeEvidence.extract(extensions) else {
            return false
        }
        return source.repository == .sensorKit && source.identifier == sleepSessionSourceToken
    }

    /// A native record ID is a UUID in its lowercase canonical text.
    static func isNativeRecordIdentifier(_ value: String) -> Bool {
        UUID(uuidString: value).map { value == $0.uuidString.lowercased() } ?? false
    }

    private static func nativeIdentifier(
        _ identifier: Identifier, value isValid: (String) -> Bool = isNativeRecordIdentifier
    ) throws -> ValidatedExchangeEvent.Identifier {
        // The exporter states only the original identifier and its store namespace. Do not
        // silently accept additional references, validity periods or alternate meanings.
        guard identifier.type == nil, identifier.use == nil, identifier.period == nil, identifier.assigner == nil,
              identifier.extension?.isEmpty != false,
              let system = identifier.system?.value?.url.absoluteString, (1...512).contains(system.utf8.count),
              let value = identifier.value?.value?.string, isValid(value) else {
            throw FHIRValidationClient.invalid
        }
        _ = try BusinessIdentifier(identifier)
        return .init(system: system, value: value)
    }
}
