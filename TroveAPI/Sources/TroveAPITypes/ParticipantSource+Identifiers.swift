//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract


extension Components.Schemas.ParticipantSource {
    /// The sleep-session identifier forms Trove discloses and admits: canonical UUID text, entirely uppercase as `NSUUID`
    /// writes it or entirely lowercase. SensorKit documents `SRSleepSession.identifier` only as a string, so the app
    /// withholds any other form instead of letting it block the session.
    public static func isSleepSessionIdentifier(_ value: String) -> Bool {
        UUID(uuidString: value).map { value == $0.uuidString || value == $0.uuidString.lowercased() } ?? false
    }

    /// Clear native IDs remain separate from keyed Grove identities and installation credentials.
    /// The store-scoped namespace survives key rotation and reinstall; it conveys no authority.
    public func nativeRecordIdentifierSystem() throws -> IdentifierSystem {
        _ = try identifierSystems()
        return try IdentifierSystem(identifierRoot + "/NamingSystem/" + repositoryKind.rawValue + "-native-record")
    }

    /// SensorKit names its sleep sessions in a key space of their own, separate from the store's native record IDs.
    public func sleepSessionIdentifierSystem() throws -> IdentifierSystem {
        _ = try identifierSystems()
        guard repositoryKind == .sensorkit else {
            throw ExchangeIdentityError.invalidIdentifierSystem(identifierRoot)
        }
        return try IdentifierSystem(identifierRoot + "/NamingSystem/sensorkit-sleep-session")
    }

    /// Derives Grove's complete namespace set from the immutable server assignment.
    /// Installations recover this context without changing the participant source identity.
    public func identifierSystems() throws -> DeploymentIdentifierSystems {
        guard (1...256).contains(identifierRoot.utf8.count),
              let key = UUID(uuidString: keyID), keyID == key.uuidString.lowercased(),
              repositoryScope.system == identifierRoot + "/repository",
              repositoryScope.value == repositoryKind.rawValue else {
            throw ExchangeIdentityError.invalidIdentifierSystem(identifierRoot)
        }
        let systems = try DeploymentIdentifierSystems.derived(
            root: IdentifierSystem(identifierRoot), keyID: keyID, epoch: KeyEpoch(keyEpoch)
        )
        guard systems.recordVersion.rawValue.utf8.elementsEqual(eventIdentifierSystem.utf8) else {
            throw ExchangeIdentityError.invalidIdentifierSystem(eventIdentifierSystem)
        }
        return systems
    }
}


extension Components.Schemas.ParticipantSourceRegistration {
    /// Either revocation permanently disables this installation.
    public var isRevoked: Bool { source.revokedAt != nil || installation.revokedAt != nil }
}


extension Components.Schemas.ProblemDetails {
    /// A terminal server refusal for a write authenticated by this source installation.
    public var reportsInactiveInstallation: Bool {
        status == 409 && ["Source installation is not active", "Logical source is not active", "Source binding is not active"].contains(detail)
    }
}
