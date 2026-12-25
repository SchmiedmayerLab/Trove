//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import CryptoKit
import Foundation
import Security
import TroveAPIClient
import TroveAPITypes


/// The account outbox and the HealthKit collection journal share one installation per account and device.
struct AccountAttributeInstallation: Codable {
    let id: UUID
    let credential: Data
    let sourceID: String?

    private static func query(_ scope: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.troveplatform.app.account-attributes",
            kSecAttrAccount as String: scope
        ]
    }

    static func collectionSources(in journal: EventDeliveryJournal) async throws -> [EventDeliveryJournal.SourceSetup] {
        try await journal.sourceSetups().filter {
            $0.binding?.source.repositoryKind == .healthkit || (try? HealthKitQueryDefinition(bytes: $0.queryDefinition)) != nil
        }
    }

    static func checkCollectionSource(_ source: EventDeliveryJournal.SourceSetup, in journal: EventDeliveryJournal) throws {
        let key = try HealthDataStorage.directory(for: journal.scope, root: URL(filePath: "/")).lastPathComponent
        try AccountAttributeOutbox(account: key, installation: source.registrationID).requireActive(revoked: source.isRevoked)
    }

    static func createCollectionSource(in journal: EventDeliveryJournal, definition: Data) async throws -> EventDeliveryJournal.SourceSetup {
        let scope = try HealthDataStorage.directory(for: journal.scope, root: URL(filePath: "/")).lastPathComponent
        guard let installation = try existing(scope: scope) else {
            return try await journal.createSource(localID: UUID(), queryDefinition: definition)
        }
        try AccountAttributeOutbox(account: scope, installation: installation.id).requireActive()
        return try await journal.createSource(localID: installation.id, queryDefinition: definition, installationCredential: installation.credential)
    }

    @MainActor
    static func resolve(in journal: EventDeliveryJournal, scope: String, checkSession: () throws -> Void) async throws -> Self {
        let sources = try await collectionSources(in: journal)
        try checkSession()
        guard sources.count <= 1 else { throw EventDeliveryJournal.JournalError.sourceConflict }
        if let source = sources.first {
            try checkCollectionSource(source, in: journal)
            let saved = try existing(scope: scope)
            let credential = try await journal.installationCredential(for: source.localID)
            try checkSession()
            if let saved {
                guard saved.id == source.registrationID, saved.credential == credential,
                      saved.sourceID == nil || source.binding == nil || saved.sourceID == source.binding?.source.id else {
                    throw EventDeliveryJournal.JournalError.sourceConflict
                }
            }
            let installation = Self(id: source.registrationID, credential: credential, sourceID: source.binding?.source.id ?? saved?.sourceID)
            if saved == nil { try installation.persist(scope: scope) }
            return installation
        }
        return try resolveWithoutCollection(scope: scope)
    }

    static func resolveWithoutCollection(scope: String) throws -> Self {
        if let saved = try existing(scope: scope) {
            try AccountAttributeOutbox(account: scope, installation: saved.id).requireActive()
            return saved
        }
        let key = SymmetricKey(size: .bits256)
        let state = Self(id: UUID(), credential: key.withUnsafeBytes { Data($0) }, sourceID: nil)
        try state.persist(scope: scope)
        return state
    }

    private static func existing(scope: String) throws -> Self? {
        var query = query(scope)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let bytes = result as? Data else { throw TroveAccountError.clientUnavailable }
            let saved = try JSONDecoder().decode(Self.self, from: bytes)
            guard saved.credential.count == 32, saved.sourceID.map({ UUID(uuidString: $0) != nil }) ?? true else {
                throw EventDeliveryJournal.JournalError.sourceConflict
            }
            return saved
        case errSecItemNotFound: return nil
        default: throw TroveAccountError.clientUnavailable
        }
    }

    private func persist(scope: String) throws {
        var attributes = Self.query(scope)
        attributes[kSecValueData as String] = try JSONEncoder().encode(self)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw TroveAccountError.clientUnavailable }
    }

    @MainActor
    func register(client: Client, scope: String, checkSession: () throws -> Void) async throws -> String {
        let outbox = AccountAttributeOutbox(account: scope, installation: id)
        let registration: Components.Schemas.ParticipantSourceRegistration
        try checkSession()
        if sourceID != nil {
            let response = try await client.getParticipantSourceInstallation(.init(path: .init(registrationId: id.uuidString.lowercased())))
            try checkSession()
            guard case .ok(let reply) = response else { throw TroveAccountError.clientUnavailable }
            registration = try reply.body.json
        } else {
            let response = try await client.postParticipantSources(.init(body: .json(.init(
                registrationID: id.uuidString.lowercased(), repositoryKind: .healthkit, credentialBase64: credential.base64EncodedString()
            ))))
            try checkSession()
            if case .conflict(let conflict) = response { try outbox.checkConflict(conflict.body.applicationProblemJson) }
            guard case .ok(let reply) = response else { throw TroveAccountError.clientUnavailable }
            registration = try reply.body.json
        }
        guard UUID(uuidString: registration.installation.registrationID) == id, registration.source.repositoryKind == .healthkit,
              UUID(uuidString: registration.source.id) != nil, registration.installation.sourceID == registration.source.id,
              sourceID == nil || sourceID == registration.source.id else {
            throw EventDeliveryJournal.JournalError.sourceConflict
        }
        try outbox.requireActive(revoked: registration.isRevoked)
        if sourceID == nil {
            let confirmed = Self(id: id, credential: credential, sourceID: registration.source.id)
            let data = try JSONEncoder().encode(confirmed)
            guard SecItemUpdate(Self.query(scope) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess else {
                throw TroveAccountError.clientUnavailable
            }
        }
        return registration.source.id
    }
}
