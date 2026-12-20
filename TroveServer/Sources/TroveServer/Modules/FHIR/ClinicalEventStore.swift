//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import SQLKit
import TroveAPITypes


/// Immutable point-event history and exact study grants. Revision selection never grants authority.
struct ClinicalEventStore: Sendable {
    private struct Acceptance: Sendable {
        let receipt: ClinicalEventReceipt
        let source: SourceBinding
        let intent: String
        let digest: String
        let auditContext: AuditEvent.Context
        let providerRegistrationID: UUID?
    }

    let database: any Database

    /// Repository-level diagnostic for isolated tests; not a participant or researcher API.
    /// Future exports must authorize their caller and project independently allowed fields;
    /// this availability count does not authorize disclosure of an entire supporting response or Bundle.
    func effectiveGrantCount(studyID: UUID, currentOnly: Bool = true) async throws -> Int {
        let sql = try sql(on: database)
        let eligible = StudyDataQuery.eligibleOutputs(studyID: studyID, versions: currentOnly ? .current : .history, on: sql)
        let row = try await sql.raw("""
            WITH eligible AS (\(eligible)) SELECT COUNT(*) AS count FROM eligible
            """)
            .first()
        guard let row else { throw ServerError.unexpectedError }
        return try row.decode(column: "count", as: Int.self)
    }

    func accept(
        _ event: ValidatedExchangeEvent, sourceID: UUID, targets: [ClinicalEventTarget], installation: SourceInstallationProof
    ) async throws -> ClinicalEventReceipt {
        let context = try AuthContext.checkIsParticipant()
        do {
            return try await CollectionClosedRefusal.committing(on: database, eventClosure: {
                try CollectionClosedRefusal.binding(event, sourceID: sourceID, installation: installation, targets: targets)
            }) { transaction in
                let source = try await self.lockSourceOwner(sourceID: sourceID, context: context, on: transaction)
                _ = try await installation.validate(source: source, on: transaction)
                return try await self.acceptAuthorized(
                    event, source: source, targets: targets, auditContext: context.auditContext, on: transaction
                )
            }
        } catch where (error as? any DatabaseError)?.isConstraintFailure == true {
            throw ServerError.conflict("Clinical event identity or scoped output binding conflicts with retained history")
        }
    }

    /// The worker's checkpoint, source and connection fences share the custody transaction.
    func accept(
        _ event: ValidatedExchangeEvent, commandID: UUID, worker: ProviderWorkerAuthority, on transaction: any Database
    ) async throws -> ClinicalEventReceipt {
        let authorization = try await worker.lock(on: transaction)
        guard event.retraction == nil, !event.outputs.isEmpty,
              event.outputs.allSatisfy({ $0.sourceTypeIdentifier == worker.sourceToken }) else { throw ProviderFailure.scopeLost }
        try validateSource(event, source: authorization.source)
        let targets = try ProviderDemandStore.targets(for: event.collectionOutputs, demands: authorization.demands)
        let sql = try sql(on: transaction)
        if let retained = try await sql.raw("""
            SELECT * FROM clinical_events WHERE identifier_system = \(bind: event.eventIdentifierSystem)
                AND identifier_value = \(bind: event.eventIdentifierValue) AND source_id = \(bind: authorization.source.id)
            """)
            .first() {
            let eventID = try retained.decode(column: "id", as: UUID.self)
            let bytes = try retained.decode(column: "raw_bytes", as: Data.self)
            guard try ClinicalRecordEquivalence.accepts(event.rawBytes, asRepresentationOf: bytes) else {
                throw ServerError.conflict("Provider record version conflicts with retained content")
            }
            _ = try await ClinicalAttributionStore(database: transaction).attribute(
                eventID: eventID, commandID: commandID, targets: targets, authorization: authorization, sourceToken: worker.sourceToken
            )
            return try ClinicalEventReceipt(row: retained)
        }
        return try await CollectionClosedRefusal.endingProviderScope {
            try await acceptAuthorized(
                event,
                source: authorization.source,
                targets: targets,
                auditContext: authorization.audit,
                on: transaction,
                providerRegistrationID: authorization.registrationID
            )
        }
    }

    private func acceptAuthorized(
        _ event: ValidatedExchangeEvent,
        source: SourceBinding,
        targets: [ClinicalEventTarget],
        auditContext: AuditEvent.Context,
        on transaction: any Database,
        providerRegistrationID: UUID? = nil
    ) async throws -> ClinicalEventReceipt {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        try validateBounds(event)
        try ClinicalGraphStore.validate(event)
        try validateSource(event, source: source)
        let revision = try ClinicalRecordRevision(event)
        let intent = try ClinicalEventIntent(targets: targets)
        guard event.retraction == nil ? !targets.isEmpty : targets.isEmpty else {
            throw ServerError.badRequest("Active events require study targets; retractions must not grant study access")
        }
        let digest = SHA256.hash(data: event.rawBytes).map { String(format: "%02x", $0) }.joined()
        let representations = ClinicalEventRepresentationStore(
            database: transaction, source: source, auditContext: auditContext, providerRegistrationID: providerRegistrationID
        )
        if let receipt = try await representations.replay(event, intent: intent, digest: digest) {
            return receipt
        }
        let receivedAt = Date()
        let grants = ClinicalGrantStore(
            database: transaction,
            source: source,
            auditContext: auditContext,
            acceptedAt: receivedAt,
            providerRegistrationID: providerRegistrationID
        )
        let authorities = try await grants.authorities(outputs: event.collectionOutputs, intent: intent, requireCustodyCoverage: true)
        let receipt = ClinicalEventReceipt(
            eventID: UUID(),
            sourceID: source.id,
            producerEventIdentifier: .init(system: event.eventIdentifierSystem, value: event.eventIdentifierValue),
            payloadSHA256: digest,
            targetIntentSHA256: intent.sha256,
            receivedAt: receivedAt,
            nodeCount: event.nodes.count
        )
        let acceptance = Acceptance(
            receipt: receipt,
            source: source,
            intent: intent.serialized,
            digest: digest,
            auditContext: auditContext,
            providerRegistrationID: providerRegistrationID
        )
        try await insert(event, revision: revision, acceptance: acceptance, authorities: authorities, on: transaction)
        guard let persisted = try await representations.replay(event, intent: intent, digest: digest) else {
            throw ServerError.unexpectedError
        }
        return persisted
    }

    private func validateBounds(_ event: ValidatedExchangeEvent) throws {
        guard (1...512).contains(event.nodes.count),
              event.retraction == nil || (event.nodes.filter { $0.resourceType == "Provenance" }.count == 1
                && event.nodes.allSatisfy { $0.resourceType == "Provenance" || $0.resourceType == "Device" } && event.participants.isEmpty),
              event.outputs.count <= event.nodes.count,
              !event.rawBytes.isEmpty, event.rawBytes.count <= FHIRValidationClient.maximumBytes, !event.validatorIdentity.isEmpty,
              Set(event.nodes.map(\.fullURL)).count == event.nodes.count,
              Set(event.nodes.map(\.ordinal)) == Set(0..<event.nodes.count),
              Set(event.outputs.map(\.fullURL)).count == event.outputs.count,
              event.outputs.allSatisfy({ output in
                  event.nodes.contains { $0.fullURL == output.fullURL && $0.resourceType == output.value.resourceType }
              }) else {
            throw ServerError.badRequest("Unsupported or unbounded immutable point event")
        }
    }

    func lockSourceOwner(
        sourceID: UUID, context: AuthContext, on transaction: any Database, requireActive: Bool = true
    ) async throws -> SourceBinding {
        let sql = try sql(on: transaction)
        // Registration/revocation use the same participant lock. Consent uses participant→enrollment.
        let owner = try await sql.raw("""
            UPDATE participants SET id = id
            WHERE identity_provider_issuer = \(bind: context.issuer) AND identity_provider_id = \(bind: context.subject)
            RETURNING id
            """)
            .first()
        guard let owner else { throw ServerError.notFound("Source binding not found") }
        let participantID = try owner.decode(column: "id", as: UUID.self)
        let row = try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: sourceID) AND participant_id = \(bind: participantID)").first()
        guard let row else { throw ServerError.notFound("Source binding not found") }
        let source = try SourceBinding(row: row)
        guard !requireActive || (source.revokedAt == nil && source.kind == .participantApp) else {
            throw ServerError.conflict("Source binding is not active")
        }
        if requireActive { try await RecoverySourceRetirement.requireActive(source, on: transaction) }
        return source
    }

    private func validateSource(_ event: ValidatedExchangeEvent, source: SourceBinding) throws {
        let participant = ValidatedExchangeEvent.Identifier(system: source.participantIdentifierSystem, value: source.participantIdentifierValue)
        let namespaces = try SourceIdentityNamespaces.assign(root: source.identifierRoot, keyID: source.keyID, epoch: source.keyEpoch)
        // Registered source ownership establishes authority; knowledge of an opaque version does not.
        let lifecycleSystem = event.retraction == nil ? namespaces.recordVersion : namespaces.recordRetraction
        let nativeIdentifiersMatch: Bool
        switch source.kind {
        case .participantApp:
            nativeIdentifiersMatch = try FHIRNativeRecordIdentifiers.areRegistered(in: event, to: source)
        case .serverWorker:
            nativeIdentifiersMatch = event.nativeRecordIdentifiers.isEmpty && event.sleepSessionIdentifiers.isEmpty
                && event.syncRecordIdentifiers.isEmpty
        case .taskResponseWorker:
            throw ServerError.forbidden("Task responses require receipt-scoped clinical admission")
        }
        // A shared record is retracted only on HealthKit's own deletion report for it. No other repository reports
        // deletions, and a sample that is merely absent on one installation produces no event at all.
        guard event.retraction == nil || source.repositoryKind == .healthKit else {
            throw ServerError.forbidden("Only a HealthKit source can retract a source record")
        }
        guard event.eventIdentifierSystem == lifecycleSystem.rawValue,
              event.deploymentIdentifiers.matches(namespaces, provider: source.kind == .serverWorker),
              nativeIdentifiersMatch,
              event.outputs.allSatisfy({ source.matchesOutputRepository($0.sourceRepositoryKind) }),
              event.retraction == nil ? event.participants == [participant] : event.participants.isEmpty else {
            throw ServerError.forbidden("Event identity does not match the registered participant source")
        }
    }

    private func insert(
        _ event: ValidatedExchangeEvent,
        revision: ClinicalRecordRevision,
        acceptance: Acceptance,
        authorities: [ClinicalGrantStore.Authority],
        on transaction: any Database
    ) async throws {
        let sql = try sql(on: transaction)
        let receipt = acceptance.receipt
        try await sql.raw("""
            INSERT INTO clinical_events (id, source_id, identifier_system, identifier_value, raw_bytes, raw_sha256,
                validator_identity, target_intent, received_at, node_count)
            VALUES (\(bind: receipt.eventID), \(bind: receipt.sourceID), \(bind: event.eventIdentifierSystem),
                \(bind: event.eventIdentifierValue), \(bind: event.rawBytes), \(bind: acceptance.digest), \(bind: event.validatorIdentity),
                \(bind: acceptance.intent), \(bind: receipt.receivedAt), \(bind: receipt.nodeCount))
            """)
            .run()
        let records = ClinicalRecordStore(sql: sql)
        let grants = ClinicalGrantStore(
            database: transaction,
            source: acceptance.source,
            auditContext: acceptance.auditContext,
            acceptedAt: receipt.receivedAt,
            providerRegistrationID: acceptance.providerRegistrationID
        )
        let recordID = try await records.insert(revision, eventID: receipt.eventID, sourceID: receipt.sourceID)
        if event.retraction != nil {
            try await records.retract(recordID: recordID, sourceID: receipt.sourceID, eventID: receipt.eventID)
        }
        let nodeIDs = Dictionary(uniqueKeysWithValues: event.nodes.map { ($0.fullURL, UUID()) })
        for node in event.nodes {
            guard let nodeID = nodeIDs[node.fullURL] else { throw ServerError.unexpectedError }
            try await sql.raw("""
                INSERT INTO clinical_event_nodes (id, event_id, source_id, full_url, ordinal, resource_type)
                VALUES (\(bind: nodeID), \(bind: receipt.eventID), \(bind: receipt.sourceID),
                    \(bind: node.fullURL), \(bind: node.ordinal), \(bind: node.resourceType))
                """)
                .run()
            if let output = event.outputs.first(where: { $0.fullURL == node.fullURL }) {
                let bindingID = try await records.bind(
                    output.sourceOutputIdentifier, recordID: recordID, sourceID: receipt.sourceID, eventID: receipt.eventID
                )
                try await records.insertOutput(output, nodeID: nodeID, recordID: recordID, bindingID: bindingID, receipt: receipt)
                for authority in authorities where authority.outputs.contains(node.fullURL) {
                    _ = try await grants.insert(authority, nodeID: nodeID)
                }
            }
        }
        try await ClinicalRecordingStore.retain(event.recordings, nodes: nodeIDs, source: acceptance.source, on: transaction)
        try await ClinicalGraphStore(sql: sql).insert(event, nodeIDs: nodeIDs, receipt: receipt)
        try await AuditRepository.recordMutation(.init(
            context: acceptance.auditContext,
            action: .clinicalEventAccepted,
            scope: .participantSource(participantID: acceptance.source.participantID, sourceBindingID: receipt.sourceID),
            target: .init(id: receipt.eventID)
        ), on: transaction)
    }

    private func sql(on database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }
}
