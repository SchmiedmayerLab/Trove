//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


import Foundation
import GroveHealthKit
import TroveAPIClient


extension HealthDataSession {
    func saveAccountAttributes(in journal: EventDeliveryJournal) async throws -> HealthDataStatus {
        let key = try HealthDataStorage.directory(for: journal.scope, root: URL(filePath: "/")).lastPathComponent
        let installation = try await AccountAttributeInstallation.resolve(in: journal, scope: key, checkSession: checkSession)
        return try await saveAccountAttributes(installation: installation, key: key)
    }

    func saveAccountAttributes(installation: AccountAttributeInstallation, key: String) async throws -> HealthDataStatus {
        try checkSession()
        try await HealthKitAccountAttributes.requestAccess(using: healthKit)
        try checkSession()
        let reads = HealthKitAccountAttributes.read(from: healthKit.healthStore)
        let outbox = AccountAttributeOutbox(account: key, installation: installation.id)
        let permitted = Set(reads.map(\.attribute))
        guard !permitted.isEmpty else {
            return .noAccountAttributes
        }
        for observation in reads { try outbox.retain(observation) }
        let pending = try outbox.pending()
        let client = try api.requireClient(for: session)
        let sourceID = try await installation.register(client: client, scope: key, checkSession: checkSession)
        let headers = Operations.ObserveAccountAttribute.Input.Headers(
            troveSourceInstallationID: installation.id.uuidString.lowercased(),
            troveSourceCredential: installation.credential.base64EncodedString()
        )
        let complete = try await AccountAttributeOutbox.deliver(pending, permitted: permitted, remove: outbox.remove) { observation in
            try checkSession()
            let result = try await client.observeAccountAttribute(.init(path: .init(sourceId: sourceID), headers: headers, body: .json(observation)))
            try checkSession()
            return try outbox.delivery(for: result)
        }
        if !complete {
            return .accountAttributesRetry
        }
        return .accountAttributesSaved
    }

    func checkSession() throws {
        try CollectionRefreshDeadline.check()
        try api.validateSession(session)
    }
}
