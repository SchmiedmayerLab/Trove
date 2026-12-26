//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import TroveAPITypes


/// What collection does with a source record its converter refuses.
public enum CollectionRefusalPolicy: String, Sendable {
    /// Keep the stream's cursor before the record and stop the stream until the record can be converted.
    case block
    /// Skip the record, retain an omission entry with its reason and source identity, and continue.
    case omitRecord
}


/// A source record that collection omitted, entirely or in part. It names the record and why, never its clinical content.
public struct CollectionOmission: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The converter produced no record, and collection continued past it.
        case recordRefused = "record-refused"
        /// The record was collected, but the converter could not carry some of its fields or outputs.
        case fieldsOmitted = "fields-omitted"
    }

    /// A registered converter diagnostic and the source element it applies to.
    public struct Reason: Codable, Sendable, Hashable {
        public let code: String
        public let location: String

        public init(code: String, location: String) throws {
            guard (1...128).contains(code.utf8.count), Self.isRegisteredCode(code), (1...256).contains(location.utf8.count) else {
                throw DeliveryJournalError.invalidConfiguration
            }
            self.code = code
            self.location = location
        }

        static func isRegisteredCode(_ code: String) -> Bool {
            code.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
                !part.isEmpty && part.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { word in
                    !word.isEmpty && word.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
                }
            }
        }
    }

    /// The most reasons one omission states: every file of a clinical record that was not carried, and one more.
    public static let maximumReasons = 129
    /// The most UTF-8 bytes of all reason codes and locations together, so a stored omission stays within the journal's
    /// 32 KiB entry.
    public static let maximumReasonBytes = 22_000

    public let kind: Kind
    public let profile: String
    public let sourceTypeIdentifier: String
    public let recordSystem: String
    public let recordValue: String
    public let effectiveStart: Date
    public let effectiveEnd: Date?
    public let reasons: [Reason]
    public let consentIDs: [UUID]

    /// The local encoding of one queued target set, including its omission evidence.
    var canonicalBytes: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    private var submissionRecord: Components.Schemas.CollectionOmissionRecord {
        .init(
            kind: kind == .recordRefused ? .recordRefused : .fieldsOmitted,
            profile: profile,
            sourceTypeIdentifier: sourceTypeIdentifier,
            sourceRecord: .init(system: recordSystem, value: recordValue),
            effectiveStart: effectiveStart,
            effectiveEnd: effectiveEnd,
            reasons: reasons.map { .init(code: $0.code, location: $0.location) }
        )
    }

    init(journalBytes: Data, sha256: String) throws {
        guard journalBytes.sha256Hex == sha256 else { throw DeliveryJournalError.corruptJournal }
        do {
            self = try JSONDecoder().decode(Self.self, from: journalBytes)
        } catch {
            throw DeliveryJournalError.corruptJournal
        }
    }

    /// Reasons and consents are kept in a stable order, so the same omission has the same content.
    public init(
        kind: Kind,
        profile: String,
        sourceTypeIdentifier: String,
        recordSystem: String,
        recordValue: String,
        effectiveStart: Date,
        effectiveEnd: Date?,
        reasons: [Reason],
        consentIDs: [UUID]
    ) throws {
        let reasons = Array(Set(reasons)).sorted { ($0.code, $0.location) < ($1.code, $1.location) }
        let consents = Array(Set(consentIDs)).sorted { $0.uuidString < $1.uuidString }
        guard (1...512).contains(profile.utf8.count), (1...512).contains(sourceTypeIdentifier.utf8.count),
              (1...1024).contains(recordSystem.utf8.count), (1...256).contains(recordValue.utf8.count),
              (1...Self.maximumReasons).contains(reasons.count), (1...16).contains(consents.count),
              reasons.reduce(0, { $0 + $1.code.utf8.count + $1.location.utf8.count }) <= Self.maximumReasonBytes,
              (0...253_402_300_799).contains(effectiveStart.timeIntervalSince1970),
              effectiveEnd.map({ $0 >= effectiveStart && $0.timeIntervalSince1970 <= 253_402_300_799 }) ?? true else {
            throw DeliveryJournalError.invalidConfiguration
        }
        self.kind = kind
        self.profile = profile
        self.sourceTypeIdentifier = sourceTypeIdentifier
        self.recordSystem = recordSystem
        self.recordValue = recordValue
        self.effectiveStart = effectiveStart
        self.effectiveEnd = effectiveEnd
        self.reasons = reasons
        self.consentIDs = consents
    }

    public init(from decoder: any Decoder) throws {
        enum Keys: String, CodingKey {
            case kind, profile, sourceTypeIdentifier, recordSystem, recordValue, effectiveStart, effectiveEnd, reasons, consentIDs
        }
        let container = try decoder.container(keyedBy: Keys.self)
        try self.init(
            kind: container.decode(Kind.self, forKey: .kind),
            profile: container.decode(String.self, forKey: .profile),
            sourceTypeIdentifier: container.decode(String.self, forKey: .sourceTypeIdentifier),
            recordSystem: container.decode(String.self, forKey: .recordSystem),
            recordValue: container.decode(String.self, forKey: .recordValue),
            effectiveStart: container.decode(Date.self, forKey: .effectiveStart),
            effectiveEnd: container.decodeIfPresent(Date.self, forKey: .effectiveEnd),
            reasons: container.decode([Reason].self, forKey: .reasons),
            consentIDs: container.decode([UUID].self, forKey: .consentIDs)
        )
    }

    /// The same evidence for fewer consents.
    func targeting(_ consentIDs: [UUID]) throws -> Self {
        try Self(
            kind: kind,
            profile: profile,
            sourceTypeIdentifier: sourceTypeIdentifier,
            recordSystem: recordSystem,
            recordValue: recordValue,
            effectiveStart: effectiveStart,
            effectiveEnd: effectiveEnd,
            reasons: reasons,
            consentIDs: consentIDs
        )
    }

    /// The same evidence has one upload identity even when a later acquisition targets different consents.
    func submissionID(sourceID: UUID) throws -> UUID {
        try submissionRecord.deterministicNativeID(sourceID: sourceID)
    }

    func submission(id: UUID) -> Components.Schemas.CollectionOmission {
        .init(
            omissionId: id.uuidString.lowercased(),
            record: submissionRecord,
            consentIds: consentIDs.map { $0.uuidString.lowercased() }
        )
    }
}


extension Data {
    var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}
