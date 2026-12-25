// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import SQLKit


/// The only ways to change an execution on PostgreSQL. Each locks its row first. An attempt starts on a free execution, renews its
/// lease before it expires, and ends by its own release, its ready file, or after its lease has expired.
extension CreateStudyExports {
    func createPostgresAttemptFunctions(on sql: any SQLDatabase) async throws {
        try await createPostgresLeaseFunctions(on: sql)
        try await createPostgresExpiry(on: sql)
        try await createPostgresIndexSeal(on: sql)
    }

    private func createPostgresLeaseFunctions(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_claim_study_export(job uuid) RETURNS uuid
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            DECLARE claimed uuid;
            BEGIN
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                UPDATE public.study_export_executions
                SET attempt_id = gen_random_uuid(),
                    lease_expires_at = \(StudyExportExecution.postgresClock) + make_interval(secs => \(literal: StudyExportExecution.leaseSeconds))
                WHERE id = job AND attempt_id IS NULL
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job)
                RETURNING attempt_id INTO claimed;
                IF FOUND THEN
                    INSERT INTO public.study_export_attempts (job_id, attempt_id) VALUES (job, claimed);
                END IF;
                RETURN claimed;
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE FUNCTION public.trove_renew_study_export(job uuid, attempt uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                UPDATE public.study_export_executions
                SET lease_expires_at = \(StudyExportExecution.postgresClock) + make_interval(secs => \(literal: StudyExportExecution.leaseSeconds))
                WHERE id = job AND attempt_id = attempt AND lease_expires_at > \(StudyExportExecution.postgresClock)
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job);
                RETURN FOUND;
            END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE FUNCTION public.trove_release_study_export(job uuid, attempt uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                UPDATE public.study_export_executions SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = job AND attempt_id = attempt
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job);
                RETURN FOUND;
            END;
            $$
            """)
            .run()
    }

    private func createPostgresExpiry(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_expire_study_export(job uuid) RETURNS boolean
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            BEGIN
                PERFORM 1 FROM public.study_export_executions WHERE id = job FOR UPDATE;
                UPDATE public.study_export_executions SET attempt_id = NULL, lease_expires_at = NULL
                WHERE id = job AND lease_expires_at <= \(StudyExportExecution.postgresClock)
                    AND NOT EXISTS (SELECT 1 FROM public.study_export_files WHERE id = job);
                RETURN FOUND;
            END;
            $$
            """)
            .run()
    }

    /// Reading the whole index can take long, so it happens before publication needs the lease.
    private func createPostgresIndexSeal(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION public.trove_seal_study_export_index(job uuid, attempt uuid) RETURNS bigint
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
            DECLARE total bigint; last bigint;
            BEGIN
                SELECT count(*), coalesce(max(ordinal), 0) INTO total, last FROM public.study_export_file_members WHERE job_id = job;
                -- Distinct positive ordinals fill the range when both count and maximum match.
                IF total <> last THEN
                    RAISE EXCEPTION 'Study export member ordinals must match the record count' USING ERRCODE = '23514';
                END IF;
                UPDATE public.study_export_index_builds SET record_count = total
                WHERE job_id = job AND attempt_id = attempt AND record_count IS NULL;
                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Study export index build is missing or sealed' USING ERRCODE = '23503';
                END IF;
                RETURN total;
            END;
            $$
            """)
            .run()
    }
}
