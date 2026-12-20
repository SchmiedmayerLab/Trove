// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit


extension RecoveryProviderLink {
    /// Supplied from independently verified evidence before replay. Only the final authenticated envelope's
    /// fingerprint is retained in memory. Neither the proof nor its rotation history is a journal record.
    struct VerifiedAuthorization: Sendable {
        let link: RecoveryProviderLink
        let credentialVersion: Int64
        private let fingerprint: Data
        private let rotationAuditIDs: [UUID]

        init(
            link: RecoveryProviderLink,
            credentialVersion: Int64,
            envelope: ProviderCredentialVault.Envelope,
            vault: ProviderCredentialVault,
            rotationAuditIDs: [UUID]
        ) throws {
            guard credentialVersion > rotationAuditIDs.count else { throw RecoveryGateError.mismatch }
            _ = try vault.open(envelope, context: .init(
                participantID: link.participantID,
                registrationID: link.registrationID,
                recordID: link.connectionID,
                version: credentialVersion,
                purpose: .participantCredential
            ))
            self.link = link
            self.credentialVersion = credentialVersion
            self.rotationAuditIDs = rotationAuditIDs
            self.fingerprint = try Self.digest(envelope)
        }

        private static func digest(_ envelope: ProviderCredentialVault.Envelope) throws -> Data {
            try Data(SHA256.hash(data: Data(ProviderSQL.encode(envelope).utf8)))
        }

        func verify(_ current: Locked, on transaction: any Database) async throws {
            let connection = current.connection
            guard connection.status == .active, connection.refreshState == .ready, connection.refreshID == nil,
                  connection.credentialVersion == credentialVersion, let envelope = connection.credentialEnvelope,
                  try Self.digest(envelope) == fingerprint, try await current.capture(on: transaction) == link else {
                throw RecoveryGateError.mismatch
            }
            // Each proven rotation advances one version. From issuance onward only those exact rotations
            // are possible. Retirement or uncertainty requires a fresh link even if a later rotation exists.
            let issued = credentialVersion - Int64(rotationAuditIDs.count)
            let sql = try ProviderSQL.sql(transaction)
            let rows = try await sql.raw("""
                SELECT id, action, target_version FROM public.audit_events
                WHERE target_id = \(bind: link.connectionID)
                    AND (action = 'provider.credential.rotated'
                        OR (outcome = 'succeeded' AND action IN ('provider.credential.retired', 'provider.credential.uncertain')))
                    AND CASE WHEN target_version ~ '^[1-9][0-9]*$' THEN target_version::numeric >= \(bind: issued) ELSE true END
                ORDER BY length(target_version), target_version COLLATE "C"
                """)
                .all()
            guard rows.count == rotationAuditIDs.count else { throw RecoveryGateError.mismatch }
            for (index, row) in rows.enumerated() {
                guard try row.decode(column: "action", as: String.self) == AuditEvent.Action.providerCredentialRotated.rawValue,
                      try row.decode(column: "id", as: UUID.self) == rotationAuditIDs[index],
                      try row.decode(column: "target_version", as: String.self) == String(issued + Int64(index) + 1) else {
                    throw RecoveryGateError.mismatch
                }
            }
        }
    }
}


extension RecoveryProviderLink.Locked {
    /// Link and disconnect audits share the generation counter. Only links and rotations advance credentials.
    /// Each journaled disconnect has already been checked against its own audit or is checked in the same transaction.
    func verifyTransitions(disconnects: Int64, on transaction: any Database) async throws {
        let sql = try ProviderSQL.sql(transaction)
        guard try await sql.raw("""
            WITH transitions AS (
                SELECT CASE WHEN target_version ~ '^[1-9][0-9]*$' THEN target_version::numeric ELSE 0 END AS version,
                    action = 'provider.link.completed' AS linked,
                    action = 'provider.connection.disconnected' AS disconnected,
                    action = 'provider.credential.rotated' AS rotated,
                    participant_id = \(bind: connection.participantID) AND provider_registration_id = \(bind: connection.registrationID)
                        AND scope_kind = 'participant_provider' AND outcome = 'succeeded' AS scoped,
                    actor_issuer = \(bind: RedactedSQLBind(value: owner.issuer))
                        AND actor_subject = \(bind: RedactedSQLBind(value: owner.subject)) AS participant,
                    initiator_issuer = \(bind: RedactedSQLBind(value: owner.issuer))
                        AND initiator_subject = \(bind: RedactedSQLBind(value: owner.subject))
                        AND executing_client_id = actor_subject AS worker
                FROM public.audit_events WHERE target_id = \(bind: connection.id)
                    AND action IN ('provider.link.completed', 'provider.connection.disconnected', 'provider.credential.rotated')
            )
            SELECT 1 FROM transitions
            HAVING count(*) FILTER (WHERE NOT rotated) = \(bind: connection.generation)
                AND count(DISTINCT version) FILTER (WHERE NOT rotated) = \(bind: connection.generation)
                AND count(*) FILTER (WHERE disconnected) = \(bind: disconnects)
                AND count(*) FILTER (WHERE NOT disconnected) = \(bind: connection.credentialVersion)
                AND count(DISTINCT version) FILTER (WHERE rotated) = count(*) FILTER (WHERE rotated)
                AND bool_and((scoped AND CASE WHEN rotated THEN worker AND version BETWEEN 2 AND \(bind: connection.credentialVersion)
                    ELSE (disconnected OR (linked AND participant)) AND version BETWEEN 1 AND \(bind: connection.generation) END) IS TRUE)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
