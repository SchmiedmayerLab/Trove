// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
@testable import TroveServer


extension DatabaseRuntimePrivilegesTests {
    /// The rows that the check of a captured record or task reads, with the columns that the server may change afterwards.
    /// Stored artifacts are left out: the server can change them, so every request checks them.
    /// Every request checks the tasks, owners and pauses. `StudyExportCaptureStore.requiresClinicalCheck` covers the columns that
    /// the check of a clinical record reads. A revoked installation has no effect on stored records, and an observation receives
    /// its source before it can be captured.
    private static let exportEvidence: [String: Set<String>] = [
        "clinical_events": [], "clinical_event_representations": [], "clinical_event_nodes": [], "clinical_point_facts": [],
        "clinical_source_records": [], "clinical_record_events": [], "clinical_output_bindings": [], "clinical_record_retractions": [],
        "clinical_retraction_reversals": [], "clinical_questionnaire_contexts": [], "clinical_point_derivations": [],
        "clinical_recording_attachments": [], "recording_transfers": [], "recording_transfer_attempts": [], "recording_transfer_receipts": [],
        "collection_omissions": [], "collection_omission_targets": [], "collection_omission_reasons": [],
        "study_data_grants": [], "published_studies": [], "enrollment_consents": [], "study_lifecycle_transitions": [],
        "task_sessions": [], "task_completions": [], "task_failures": [], "task_excusals": [],
        "task_observation_sources": [], "task_observation_derivations": ["source_id"],
        "study_export_capture_members": [], "study_export_jobs": [],
        "source_bindings": ["revoked_at"],
        "questionnaire_language_approvals": ["revoked_at", "revoked_by_issuer", "revoked_by_subject"],
        "task_occurrences": ["invalidated_version", "invalidated_at"],
        "enrollments": ["current_revision", "state_version", "ends_at", "withdrawn_at", "updated_at", "task_closure_base"]
    ]

    @Test
    func runtimeChangesOnlyTheExportEvidenceThatLaterRequestsCheck() async throws {
        try await Self.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            // Startup refuses a role with further privileges on these tables.
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            for (table, changing) in Self.exportEvidence {
                let row = try #require(try await sql.raw("""
                    SELECT has_table_privilege(current_user, \(bind: "public." + table), 'DELETE,TRUNCATE') AS removes,
                        (SELECT COALESCE(string_agg(a.attname::text, ','), '') FROM pg_catalog.pg_attribute a
                            WHERE a.attrelid = to_regclass(\(bind: "public." + table)) AND a.attnum > 0 AND NOT a.attisdropped
                                AND has_column_privilege(current_user, a.attrelid, a.attnum, 'UPDATE')) AS changes
                    """)
                    .first())
                let removes = try row.decode(column: "removes", as: Bool.self)
                let changes = try row.decode(column: "changes", as: String.self)
                #expect(!removes, "\(table)")
                #expect(Set(changes.split(separator: ",").map(String.init)) == changing, "\(table)")
            }
        }
    }
}
