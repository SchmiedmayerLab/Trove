//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Foundation
import Security
import TroveAPIClient
import TroveAPITypes


/// One device-only item per explicit read avoids imposing a shared Keychain item size limit on unrelated characteristics.
struct AccountAttributeOutbox {
    typealias Observation = Components.Schemas.AccountAttributeObservation
    enum Delivery { case accepted, rejected, retry }

    let scope: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.troveplatform.app.account-observations." + scope]
    }

    // Separate service so retiring the read queue cannot erase the permanent revocation.
    private var revocation: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.troveplatform.app.revoked-healthkit",
            kSecAttrAccount as String: scope
        ]
    }

    init(scope: String) {
        self.scope = scope
    }

    init(account: String, installation: UUID) {
        self.init(scope: account + "." + installation.uuidString)
    }

    @MainActor
    static func deliver(
        _ observations: [Observation],
        permitted: Set<Components.Schemas.AccountAttribute>,
        remove: (Observation) throws -> Void,
        send: (Observation) async throws -> Delivery
    ) async throws -> Bool {
        var complete = true
        for observation in observations {
            try Task.checkCancellation()
            guard permitted.contains(observation.attribute) else { continue }
            switch try await send(observation) {
            case .accepted:
                try remove(observation)
            case .rejected:
                try remove(observation)
                complete = false
            case .retry:
                complete = false
            }
        }
        return complete
    }

    func requireActive(revoked: Bool = false) throws {
        if revoked {
            var marker = revocation
            marker[kSecValueData as String] = Data([1])
            marker[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(marker as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw TroveAccountError.clientUnavailable }
        } else {
            let status = SecItemCopyMatching(revocation as CFDictionary, nil)
            if status == errSecItemNotFound {
                return
            }
            guard status == errSecSuccess else { throw TroveAccountError.clientUnavailable }
        }
        // Retry cleanup on restart if the process stopped after committing the marker.
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TroveAccountError.clientUnavailable }
        throw EventDeliveryJournal.JournalError.sourceRevoked
    }

    func delivery(for result: Operations.ObserveAccountAttribute.Output) throws -> Delivery {
        switch result {
        case .noContent: return .accepted
        // The read is ahead of the server clock and becomes eligible later.
        case .serviceUnavailable: return .retry
        case .badRequest, .forbidden, .notFound: return .rejected
        case .conflict(let conflict):
            try checkConflict(conflict.body.applicationProblemJson)
            return .rejected
        default: throw TroveAccountError.clientUnavailable
        }
    }

    func checkConflict(_ problem: Components.Schemas.ProblemDetails) throws {
        if problem.reportsInactiveInstallation {
            try requireActive(revoked: true)
        }
    }

    func retain(_ observation: Observation) throws {
        try requireActive()
        var item = query
        item[kSecAttrAccount as String] = observation.observationId
        item[kSecValueData as String] = try JSONEncoder().encode(observation)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw TroveAccountError.clientUnavailable }
    }

    func pending() throws -> [Observation] {
        var lookup = query
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        switch SecItemCopyMatching(lookup as CFDictionary, &result) {
        case errSecItemNotFound: return []
        case errSecSuccess:
            guard let rows = result as? [[String: Any]] else { throw TroveAccountError.clientUnavailable }
            let observations = try rows.map { attributes in
                guard let id = attributes[kSecAttrAccount as String] as? String else { throw TroveAccountError.clientUnavailable }
                return try load(id: id)
            }
            return observations.sorted { ($0.observedAt, $0.observationId) < ($1.observedAt, $1.observationId) }
        default: throw TroveAccountError.clientUnavailable
        }
    }

    private func load(id: String) throws -> Observation {
        var item = query
        item[kSecAttrAccount as String] = id
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw TroveAccountError.clientUnavailable
        }
        let observation = try JSONDecoder().decode(Observation.self, from: data)
        guard observation.observationId == id else { throw TroveAccountError.clientUnavailable }
        return observation
    }

    func remove(_ observation: Observation) throws {
        var item = query
        item[kSecAttrAccount as String] = observation.observationId
        let result = SecItemDelete(item as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw TroveAccountError.clientUnavailable }
    }
}
