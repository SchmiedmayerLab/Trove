// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension DatabaseRuntimePrivileges {
    static let taskObservationPrivilegeQuery: SQLQueryString = """
        SELECT NOT EXISTS (
            SELECT 1 FROM protected_relations p
            WHERE p.relname IN ('task_observation_sources', 'task_observation_derivations') AND (
                pg_catalog.has_table_privilege(current_user, p.oid, 'SELECT') <> (NOT cleanup)
                OR pg_catalog.has_table_privilege(current_user, p.oid, 'INSERT') <> (NOT cleanup)
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.pg_class c CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) acl
                    WHERE c.oid = p.oid AND acl.grantee = 0
                )
                OR EXISTS (
                    SELECT 1 FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL pg_catalog.aclexplode(a.attacl) acl
                    WHERE a.attrelid = p.oid AND a.attnum > 0 AND NOT a.attisdropped AND acl.grantee = 0
                )
            )
        )
        AND EXISTS (
            SELECT 1 FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = pg_catalog.to_regclass('public.task_observation_derivations')
                AND a.attname = 'source_id' AND a.attnum > 0 AND NOT a.attisdropped
                AND pg_catalog.has_column_privilege(current_user, a.attrelid, a.attnum, 'UPDATE') = (NOT cleanup)
        )
        AND (finalization OR ((\(taskObservationFinalizationClosed)) AND (\(taskObservationFinalizationAbsent))))
        AND NOT EXISTS (
            SELECT 1 FROM (VALUES
                ('task_observation_sources', 'task_observation_source_insert', 7, 'trove_guard_task_observation_derivation'),
                ('task_observation_sources', 'task_observation_source_no_mutation', 58, 'trove_guard_task_observation_derivation'),
                ('task_observation_derivations', 'task_observation_derivation_transition', 23, 'trove_guard_task_observation_derivation'),
                ('task_observation_derivations', 'task_observation_derivation_no_removal', 42, 'trove_guard_task_observation_derivation'),
                ('clinical_events', 'clinical_event_source_admission', 7, 'trove_guard_clinical_event_source_admission')
            ) expected(relation_name, trigger_name, trigger_type, function_name)
            WHERE (NOT finalization OR expected.trigger_name NOT IN (
                'task_observation_derivation_transition', 'clinical_event_source_admission'
            ))
            AND NOT EXISTS (
                SELECT 1 FROM protected_relations p
                JOIN pg_catalog.pg_trigger t ON t.tgrelid = p.oid
                JOIN pg_catalog.pg_proc f ON f.oid = t.tgfoid
                WHERE p.relname = expected.relation_name AND t.tgname = expected.trigger_name
                    AND t.tgfoid = pg_catalog.to_regprocedure('public.' || expected.function_name || '()')
                    AND t.tgtype = expected.trigger_type AND t.tgenabled = 'A' AND NOT t.tgisinternal
                    AND t.tgqual IS NULL AND t.tgattr::text = '' AND t.tgnargs = 0
                    AND NOT f.prosecdef AND NOT pg_catalog.has_function_privilege(current_user, f.oid, 'EXECUTE')
            )
        )
        """
}
