//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove
import Vapor


/// Serving configuration for account attribute admission and birth-date disclosure.
/// The retention period is database policy; see `CreateAccountAttributeObservations`.
final class AccountAttributeSettings: Module, Sendable {
    enum ConfigurationError: Error, Equatable {
        case invalidForwardSkew, invalidBirthDateStudies, invalidRetention, invalidMaximumObservations
    }

    static let defaultForwardSkew: TimeInterval = 5 * 60
    static let defaultMaximumObservations = 10_000
    /// Bounds the database retention policy. The upper bound keeps every cutoff within the 64-bit microsecond range.
    static let retentionBounds: ClosedRange<Int64> = 60...(100 * 365 * 86_400)

    /// How far an observation time may lie ahead of the server clock.
    let forwardSkew: TimeInterval
    /// Studies this deployment authorizes to receive birth dates. Each still needs the participant's accepted scope.
    let birthDateStudies: Set<UUID>
    /// Bounds the retained observations per participant and attribute, including unchanged rereads.
    let maximumObservations: Int

    init(
        forwardSkew: TimeInterval = AccountAttributeSettings.defaultForwardSkew,
        birthDateStudies: Set<UUID> = [],
        maximumObservations: Int = AccountAttributeSettings.defaultMaximumObservations
    ) throws {
        guard forwardSkew.isFinite, (0...3600).contains(forwardSkew) else { throw ConfigurationError.invalidForwardSkew }
        guard (1...1_000_000).contains(maximumObservations) else { throw ConfigurationError.invalidMaximumObservations }
        self.forwardSkew = forwardSkew
        self.birthDateStudies = birthDateStudies
        self.maximumObservations = maximumObservations
    }

    convenience init(forwardSkewSeconds: String?, birthDateStudies: String?, maximumObservations: String? = nil) throws {
        var skew = Self.defaultForwardSkew
        if let forwardSkewSeconds {
            guard let seconds = Int(forwardSkewSeconds), String(seconds) == forwardSkewSeconds else {
                throw ConfigurationError.invalidForwardSkew
            }
            skew = TimeInterval(seconds)
        }
        var studies: Set<UUID> = []
        if let birthDateStudies, !birthDateStudies.isEmpty {
            for entry in birthDateStudies.split(separator: ",", omittingEmptySubsequences: false) {
                guard let study = UUID(uuidString: entry.trimmingCharacters(in: .whitespaces)) else {
                    throw ConfigurationError.invalidBirthDateStudies
                }
                studies.insert(study)
            }
        }
        var maximum = Self.defaultMaximumObservations
        if let maximumObservations {
            guard let value = Int(maximumObservations), String(value) == maximumObservations else {
                throw ConfigurationError.invalidMaximumObservations
            }
            maximum = value
        }
        try self.init(forwardSkew: skew, birthDateStudies: studies, maximumObservations: maximum)
    }

    static func configured() throws -> AccountAttributeSettings {
        try AccountAttributeSettings(
            forwardSkewSeconds: Environment.get("ACCOUNT_ATTRIBUTE_FORWARD_SKEW_SECONDS"),
            birthDateStudies: Environment.get("ACCOUNT_ATTRIBUTE_BIRTH_DATE_STUDIES"),
            maximumObservations: Environment.get("ACCOUNT_ATTRIBUTE_MAXIMUM_OBSERVATIONS")
        )
    }

    /// `nil` keeps observations for the lifetime of the account.
    static func retentionSeconds(_ setting: String?) throws -> Int64? {
        guard let setting else {
            return nil
        }
        guard let seconds = Int64(setting), String(seconds) == setting, retentionBounds.contains(seconds) else {
            throw ConfigurationError.invalidRetention
        }
        return seconds
    }
}
