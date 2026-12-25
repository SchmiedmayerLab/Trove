// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension StudyExportCaptureStore {
    /// The content of the row `captured` as JSON.
    private var capturedMember: SQLQueryString {
        sql.dialect.name == "sqlite" ? "CAST(captured.member AS TEXT)" : "convert_from(captured.member, 'UTF8')::json"
    }

    /// The event of the event member `captured`.
    private var capturedEvent: SQLQueryString {
        let event: SQLQueryString = "(\(capturedMember) -> 'outputs' -> 0 ->> 'eventID')"
        return sql.dialect.name == "sqlite" ? event : "\(event)::uuid"
    }

    /// Finds a captured record that live eligibility now refuses, with one indexed query. A tombstone suppresses the source record
    /// across all versions. A value derived from a questionnaire response also needs its response to stay unambiguous and to keep an
    /// eligible value of its own event, which the capture's scope can leave out. A change that commits during the query can be missed.
    func requireNoClinicalRetractions(_ receipt: Receipt) async throws {
        guard receipt.hasClinicalEvents else {
            return
        }
        let retracted = try await sql.raw("""
            SELECT 1 FROM study_export_capture_members captured
            WHERE captured.job_id = \(bind: receipt.header.id) AND captured.record_id IS NOT NULL
                AND (\(ClinicalRecordStore.retracted("captured.record_id")) OR EXISTS (
                    SELECT 1 FROM clinical_event_nodes n
                    WHERE n.event_id = \(capturedEvent)
                        AND EXISTS (SELECT 1 FROM clinical_point_derivations derived WHERE derived.node_id = n.id)
                        AND NOT EXISTS (
                            SELECT 1 FROM study_data_grants g
                            WHERE g.node_id = n.id AND g.enrollment_id = captured.enrollment_id AND \(ClinicalGraphStore.disclosurePredicate)
                        )
                        AND \(capturedOutput("n.id"))
                ))
            LIMIT 1
            """)
            .first()
        guard retracted == nil else { throw ServerError.forbidden }
    }

    /// Whether the event member `captured` holds the output `node` of its event. The scope can leave out others.
    private func capturedOutput(_ node: SQLQueryString) -> SQLQueryString {
        if sql.dialect.name == "sqlite" {
            return """
                EXISTS (SELECT 1 FROM json_each(\(capturedMember), '$.outputs') output WHERE output.value ->> 'nodeID' = \(node))
                """
        }
        return """
            EXISTS (
                SELECT 1 FROM json_array_elements(\(capturedMember) -> 'outputs') output
                WHERE (output.value ->> 'nodeID')::uuid = \(node)
            )
            """
    }
}
