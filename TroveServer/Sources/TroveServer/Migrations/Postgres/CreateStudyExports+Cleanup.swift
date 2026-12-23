//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SQLKit


extension CreateStudyExports {
    /// The cleanup claim of an abandoned attempt and its completion after each deletion of its objects.
    func createPostgresCleanupFunctions(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_claim_study_export_cleanup(job uuid, attempt uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                -- Serialize with publication and renewal before checking the ready record.
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                IF NOT FOUND THEN
                    RETURN false;
                END IF;
                UPDATE public.study_export_attempts SET cleanup_after = \(StudyExportExecution.postgresClock) + interval '1 hour'
                WHERE job_id = job AND attempt_id = attempt AND cleanup_after <= \(StudyExportExecution.postgresClock)
                    AND NOT EXISTS (
                        SELECT 1 FROM public.study_export_executions
                        WHERE id = job AND attempt_id = attempt AND lease_expires_at > \(StudyExportExecution.postgresClock)
                    )
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job AND attempt_id = attempt);
                IF NOT FOUND THEN
                    RETURN false;
                END IF;
                UPDATE public.study_export_executions SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = job AND attempt_id = attempt;
                RETURN true;
            END;
            $$
            """)
            .run()
        // Only an attempt within its cleanup claim: the first deletion schedules the final one, the final one retires it.
        // The window also matches an attempt in the hour before its final deletion is due. Only the sweep calls this,
        // after deleting the prefix, and the cleanup login could claim such an attempt without deleting anyway.
        try await sql.raw("""
            CREATE FUNCTION public.trove_finish_study_export_cleanup(job uuid, attempt uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                UPDATE public.study_export_attempts
                SET cleanup_after = CASE WHEN last_deleted_at IS NULL THEN \(StudyExportExecution.postgresClock)
                        + make_interval(secs => \(literal: Int(ArtifactStore.finalCleanupDelay))) END,
                    last_deleted_at = coalesce(last_deleted_at, \(StudyExportExecution.postgresClock))
                WHERE job_id = job AND attempt_id = attempt
                    AND cleanup_after > \(StudyExportExecution.postgresClock)
                    AND cleanup_after <= \(StudyExportExecution.postgresClock) + interval '1 hour'
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job AND attempt_id = attempt);
                RETURN FOUND;
            END;
            $$
            """)
            .run()
    }
}
