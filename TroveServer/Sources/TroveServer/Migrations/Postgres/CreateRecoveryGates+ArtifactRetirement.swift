// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


extension CreateRecoveryGates {
    static let artifactRetirementGuards: [SQLQueryString] = [
        """
        CREATE TRIGGER recovery_artifact_retirement BEFORE INSERT OR UPDATE OR DELETE ON public.stored_artifacts
        FOR EACH ROW EXECUTE FUNCTION public.trove_recovery_artifact_retirement()
        """,
        "ALTER TABLE public.stored_artifacts ENABLE ALWAYS TRIGGER recovery_artifact_retirement"
    ]

    /// A retirement receipt survives an absent registry row and prevents reuse of its exact locator.
    static let artifactRetirement: SQLQueryString = """
        CREATE FUNCTION public.trove_recovery_artifact_retirement() RETURNS trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
        DECLARE retired boolean;
        BEGIN
            IF TG_OP = 'INSERT' THEN
                IF EXISTS (SELECT FROM public.recovery_operations WHERE retired_artifact_id = NEW.id)
                    OR (NEW.state = 'discarding' AND NOT public.trove_recovery_inactive()) THEN
                    RAISE EXCEPTION 'Artifact identity is retired' USING ERRCODE = '23514';
                END IF;
                RETURN NEW;
            END IF;
            SELECT EXISTS (SELECT FROM public.recovery_operations WHERE retired_artifact_id = OLD.id) INTO retired;
            IF TG_OP = 'DELETE' THEN
                IF retired THEN RAISE EXCEPTION 'Artifact retirement retains its locator' USING ERRCODE = '23514'; END IF;
                RETURN OLD;
            END IF;
            IF (retired AND (NEW.state <> 'discarding' OR
                (NEW.id, NEW.owner_id, NEW.purpose, NEW.digest, NEW.byte_count, NEW.study_id, NEW.group_id,
                    NEW.participant_id, NEW.source_binding_id, NEW.expires_at) IS DISTINCT FROM
                (OLD.id, OLD.owner_id, OLD.purpose, OLD.digest, OLD.byte_count, OLD.study_id, OLD.group_id,
                    OLD.participant_id, OLD.source_binding_id, OLD.expires_at)))
                OR (NEW.id IS DISTINCT FROM OLD.id AND EXISTS (SELECT FROM public.recovery_operations WHERE retired_artifact_id = NEW.id))
                OR (NEW.state = 'discarding' AND NOT retired AND NOT public.trove_recovery_inactive()) THEN
                RAISE EXCEPTION 'Artifact retirement requires its exact restriction' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END;
        $$
        """
}
