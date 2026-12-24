// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateTaskObservationFinalization {
    /// Installs the receipt-bound event header writer. The event and derivation tables carry its triggers.
    static func installHeader(on sql: any SQLDatabase) async throws {
        try await sql.raw(openHeaderAndBind).run()
        for statement in headerInstallation {
            try await sql.raw(statement).run()
        }
    }
}


extension CreateTaskObservationFinalization {
    private static let openHeaderAndBind: SQLQueryString = """
        CREATE FUNCTION public.trove_bind_task_observation_header(
            completion uuid, source uuid, version bigint, receipt text,
            event uuid, event_system text, event_value text, bundle bytea, validator text, intent text
        ) RETURNS uuid
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE
            payload jsonb;
            entry_count integer;
        BEGIN
            IF current_user <> 'trove_task_finalization_owner_draft'
                OR session_user <> 'trove_task_finalization_worker_draft'
                OR NOT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = current_user
                    AND NOT (r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole
                        OR r.rolreplication OR r.rolbypassrls OR r.rolinherit)
                    AND NOT EXISTS (
                        SELECT 1 FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid OR m.roleid = r.oid
                    )
                )
            THEN
                RAISE EXCEPTION 'Receipt finalization requires the isolated worker' USING ERRCODE = '42501';
            END IF;

            PERFORM public.trove_require_task_observation_receipt(completion, source, version, receipt);
            payload := pg_catalog.convert_from(bundle, 'UTF8')::jsonb;
            IF payload ->> 'resourceType' IS DISTINCT FROM 'Bundle'
                OR pg_catalog.jsonb_typeof(payload -> 'entry') IS DISTINCT FROM 'array'
            THEN
                RAISE EXCEPTION 'Receipt finalization requires an exchange Bundle' USING ERRCODE = '23514';
            END IF;
            entry_count := pg_catalog.jsonb_array_length(payload -> 'entry');

            INSERT INTO public.clinical_events (
                id, source_id, identifier_system, identifier_value, raw_bytes, raw_sha256,
                validator_identity, target_intent, received_at, node_count
            ) VALUES (
                event, source, event_system, event_value, bundle, pg_catalog.encode(pg_catalog.sha256(bundle), 'hex'),
                validator, intent, pg_catalog.clock_timestamp(), entry_count
            );

            UPDATE public.task_observation_derivations d SET clinical_event_id = event
            WHERE d.completion_id = completion AND d.source_id = source AND d.clinical_event_id IS NULL;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Receipt finalization lost its pending binding' USING ERRCODE = '23514';
            END IF;
            RETURN event;
        END;
        $$
        """
}


extension CreateTaskObservationFinalization {
    private static let headerInstallation: [SQLQueryString] = [
        """
        REVOKE ALL ON FUNCTION public.trove_bind_task_observation_header(uuid, uuid, bigint, text, uuid, text, text, bytea, text, text)
            FROM PUBLIC
        """,
        """
        ALTER FUNCTION public.trove_bind_task_observation_header(uuid, uuid, bigint, text, uuid, text, text, bytea, text, text)
            OWNER TO trove_task_finalization_owner_draft
        """
    ]
}
