-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT
-- psql input for the disposable synthetic databases only.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;
SET LOCAL row_security = off;
SET LOCAL statement_timeout = '15s';
SET LOCAL lock_timeout = '2s';
SET LOCAL transaction_timeout = '60s';
SET LOCAL timezone = 'UTC';
SET LOCAL datestyle = 'ISO, YMD';
SET LOCAL intervalstyle = 'iso_8601';
SET LOCAL bytea_output = 'hex';
SET LOCAL extra_float_digits = 3;

-- Reject the wrong endpoint before scanning rows. Only the physical clone
-- may be in recovery. The named stop and its exact replay position must agree.
SELECT 1 / coalesce((
    system_identifier::text = :'expected_system'
    AND current_database() = :'expected_database'
    AND current_database() ~ '^(application|realm|trove_restart_[0-9a-f]{12})$'
    AND (current_database() LIKE 'trove_restart_%' OR (SELECT timeline_id FROM pg_control_checkpoint()) = 1)
    AND CASE WHEN :'replay' = '' THEN NOT pg_is_in_recovery()
             WHEN pg_is_in_recovery() THEN
                 pg_get_wal_replay_pause_state() = 'paused'
                 AND pg_last_wal_replay_lsn()::text = :'replay'
                 AND current_setting('recovery_target_name') = 'paired_' || current_database() || '_target'
             ELSE false END
)::int, 0) AS identity_check FROM pg_control_system()
\gset

-- Refuse unexpected relations or columns in the paired fixture. In particular
-- the synthetic realm has no credential or session tables. The evidence covers
-- no sequence, so a sequence is refused as well.
WITH inventory AS (
    SELECT c.relname, c.relkind,
           array_agg(a.attname::text ORDER BY a.attnum) AS columns
    FROM pg_class c LEFT JOIN pg_attribute a
      ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r','p','f','S')
    GROUP BY c.oid, c.relname, c.relkind
)
SELECT 1 / coalesce((CASE current_database()
    WHEN 'application' THEN count(*) = 4
    WHEN 'realm' THEN count(*) = 3
    ELSE count(*) BETWEEN 1 AND 256 END AND bool_and(
    relkind NOT IN ('f','S') AND relname ~ '^[a-z_][a-z0-9_]*$'
    AND CASE WHEN current_database() LIKE 'trove_restart_%' THEN true
             WHEN relname = 'change_log' THEN columns = ARRAY['identity_id','reason']
             WHEN relname = 'measurements' AND current_database() = 'application'
                 THEN columns = ARRAY['recorded_at','subject_id','measurement']
             WHEN relname = CASE current_database() WHEN 'realm' THEN 'accounts' ELSE 'subjects' END
                 THEN columns = ARRAY['id','identity','active']
             WHEN relname = CASE current_database() WHEN 'realm' THEN 'memberships' ELSE 'study_grants' END
                 THEN columns = ARRAY['identity_id','entitlement','active']
             ELSE false END
))::int, 0) AS inventory_check, count(*) AS table_count FROM inventory
\gset

-- Resolve fixture identifiers only from the verified database. The logical
-- fixture has different relations and does not run these assertions.
SELECT current_database() IN ('application','realm') AS physical,
       current_database() = 'application' AS application
\gset
\if :physical
\if :application
\set identities subjects
\set entitlements study_grants
\set identity synthetic-participant
\set entitlement synthetic-study
SELECT 1 / ((SELECT count(*) FROM timescaledb_information.hypertables
             WHERE hypertable_schema = 'public' AND hypertable_name = 'measurements') = 1
            AND (SELECT count(*) FROM public.measurements) =
                CASE WHEN :'phase' = 'base' THEN 1 ELSE 2 END)::int AS hypertable_check
\gset
\else
\set identities accounts
\set entitlements memberships
\set identity synthetic-account
\set entitlement synthetic-team
\endif
WITH expected AS (
    SELECT :'phase' IN ('target','restored') AS active,
           'public.' || :'identities' AS ids, 'public.' || :'entitlements' AS rights
)
SELECT 1 / coalesce((
    :'phase' IN ('base','target','current','restored')
    AND (:'phase' = 'restored') = (:'replay' <> '')
    AND (SELECT count(*) = 1 AND bool_and(i.id = 1 AND i.identity = :'identity' AND i.active = e.active)
         FROM public.:"identities" i)
    AND (SELECT count(*) = 1 AND bool_and(g.identity_id = 1 AND g.entitlement = :'entitlement' AND g.active = e.active)
         FROM public.:"entitlements" g)
    AND (SELECT CASE WHEN :'phase' = 'current' THEN
             count(*) = 1 AND bool_and(identity_id = 1 AND reason = 'synthetic-change')
         ELSE count(*) = 0 END FROM public.change_log)
    AND (SELECT count(*) FROM pg_roles WHERE rolname IN ('fixture_reader','fixture_member')
         AND NOT rolcanlogin AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb
         AND NOT rolreplication AND NOT rolbypassrls) = 2
    AND has_table_privilege('fixture_reader', ids, 'SELECT') = active
    AND has_table_privilege('fixture_reader', rights, 'SELECT') = active
    AND has_table_privilege('fixture_member', ids, 'SELECT') = active
    AND has_table_privilege('fixture_member', rights, 'SELECT') = active
    AND pg_has_role('fixture_member','fixture_reader','MEMBER') = active
    AND NOT has_table_privilege('fixture_member', ids, 'UPDATE')
)::int, 0) AS authority_check FROM expected e
\gset
\endif

SELECT system_identifier::text, datname, d.oid, nspname, n.oid, :table_count
FROM pg_control_system(), pg_database d, pg_namespace n
WHERE datname = current_database() AND nspname = 'public';

-- Fixed-width sorted row hashes preserve duplicates without returning rows.
-- The extra row makes overflow an error, never a matching truncated prefix.
-- Deparse under the fixed search path. OIDs join catalogs but never identify
-- objects in the portable schema digest. Internal trigger names embed OIDs.
-- A dump and restore flattens nested AND and OR operands, so every
-- expression and view is printed without the parentheses that only show it.
WITH relations AS (
    SELECT oid, relname, relkind, relpersistence, reloptions, relrowsecurity, relforcerowsecurity
    FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p')
), triggers AS (
    SELECT r.relname, t.oid, t.tgenabled, t.tgtype, t.tgfoid, t.tgisinternal, t.tgconstraint
    FROM relations r JOIN pg_trigger t ON t.tgrelid = r.oid
), evidence(kind, item) AS (
    SELECT 'schema', jsonb_build_array('table', relname, relkind, relpersistence, reloptions,
        relrowsecurity, relforcerowsecurity)
    FROM relations
    UNION ALL
    SELECT 'schema', jsonb_build_array('view', relname, relkind, reloptions, pg_get_viewdef(oid, true))
    FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('v','m')
    UNION ALL
    SELECT 'schema', jsonb_build_array('column', r.relname, a.attname,
        row_number() OVER (PARTITION BY r.oid ORDER BY a.attnum), format_type(a.atttypid, a.atttypmod),
        a.attnotnull, a.attidentity, a.attgenerated, a.attcollation::regcollation::text,
        pg_get_expr(d.adbin, d.adrelid, true))
    FROM relations r JOIN pg_attribute a ON a.attrelid = r.oid
    LEFT JOIN pg_attrdef d ON d.adrelid = r.oid AND d.adnum = a.attnum
    WHERE a.attnum > 0 AND NOT a.attisdropped
    UNION ALL
    SELECT 'schema', jsonb_build_array('constraint', r.relname, c.conname, c.contype,
        c.convalidated, c.conenforced, pg_get_constraintdef(c.oid, true))
    FROM relations r JOIN pg_constraint c ON c.conrelid = r.oid
    UNION ALL
    SELECT 'schema', jsonb_build_array('index', r.relname, i.indisunique, i.indisvalid, i.indisready,
        pg_get_indexdef(i.indexrelid, 0, true))
    FROM relations r JOIN pg_index i ON i.indrelid = r.oid
    UNION ALL
    SELECT 'schema', jsonb_build_array('trigger', t.relname, t.tgenabled, t.tgtype,
        t.tgfoid::regprocedure::text, CASE WHEN t.tgisinternal THEN c.conname::text
                                         ELSE pg_get_triggerdef(t.oid, true) END)
    FROM triggers t LEFT JOIN pg_constraint c ON c.oid = t.tgconstraint
    UNION ALL
    SELECT 'schema', jsonb_build_array('policy', r.relname, p.polname, p.polcmd, p.polpermissive,
        ARRAY(SELECT CASE WHEN role_id = 0 THEN NULL ELSE pg_get_userbyid(role_id)::text END COLLATE "C"
              FROM unnest(p.polroles) AS roles(role_id) ORDER BY 1),
        pg_get_expr(p.polqual, p.polrelid, true), pg_get_expr(p.polwithcheck, p.polrelid, true))
    FROM relations r JOIN pg_policy p ON p.polrelid = r.oid
    UNION ALL
    SELECT 'schema', jsonb_build_array('routine', p.oid::regprocedure::text,
        pg_get_userbyid(p.proowner), pg_get_functiondef(p.oid))
    FROM pg_proc p WHERE p.prokind IN ('f','p','w') AND
        (p.pronamespace = 'public'::regnamespace OR p.oid IN (SELECT tgfoid FROM triggers))
    UNION ALL
    SELECT 'roles', jsonb_build_array(oid, rolname, rolsuper, rolinherit, rolcreaterole,
        rolcreatedb, rolcanlogin, rolreplication, rolconnlimit, rolvaliduntil, rolbypassrls)
    FROM pg_roles
    UNION ALL
    SELECT 'memberships', jsonb_build_array(roleid, member, grantor, admin_option, inherit_option, set_option)
    FROM pg_auth_members
    UNION ALL
    SELECT 'grants', jsonb_build_array('database', oid, datdba, datacl)
    FROM pg_database WHERE datname = current_database()
    UNION ALL
    SELECT 'grants', jsonb_build_array('schema', oid, nspowner, nspacl)
    FROM pg_namespace WHERE nspname = 'public'
    UNION ALL
    SELECT 'grants', jsonb_build_array('relation', oid, relname, relkind, relowner, relacl)
    FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p','S','v','m')
    UNION ALL
    SELECT 'grants', jsonb_build_array('column', attrelid, attname, attacl)
    FROM pg_attribute JOIN pg_class ON attrelid = pg_class.oid
    WHERE relnamespace = 'public'::regnamespace AND attacl IS NOT NULL
    UNION ALL
    SELECT 'grants', jsonb_build_array('default', defaclrole, defaclnamespace, defaclobjtype, defaclacl)
    FROM pg_default_acl WHERE defaclnamespace IN (0, 'public'::regnamespace)
    UNION ALL
    SELECT 'grants', jsonb_build_array('routine', oid, proname, proowner, proacl)
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace
    LIMIT 16385
), hashes AS (
    SELECT kind, sha256(convert_to(item::text, 'UTF8')) AS h, count(*) OVER () AS total FROM evidence
)
SELECT k, count(h) / (coalesce(max(total), 0) <= 16384)::int,
       encode(sha256(coalesce(string_agg(h, ''::bytea ORDER BY h), ''::bytea)), 'hex')
FROM (VALUES ('roles'), ('memberships'), ('grants'), ('schema')) AS categories(k)
LEFT JOIN hashes ON k = kind GROUP BY k ORDER BY k COLLATE "C";

-- A token-bearing relation in the logical fixture must be empty. Check
-- existence only, so no token value is read or silently omitted from a match.
SELECT CASE WHEN EXISTS (
    SELECT 1 FROM pg_attribute
    WHERE attrelid = c.oid AND attnum > 0 AND NOT attisdropped
      AND attname ~* '(^|_)(password|token|private_key|client_secret|api_key)($|_)'
) THEN format($empty$
    SELECT 'table', %L, 1 / (NOT EXISTS (SELECT 1 FROM public.%I))::int - 1,
           encode(sha256(''::bytea), 'hex')
$empty$, relname, relname)
ELSE format($query$
    SELECT 'table', %L, count(*) / (count(*) <= 100000)::int,
           encode(sha256(coalesce(string_agg(h, ''::bytea ORDER BY h), ''::bytea)), 'hex')
    FROM (SELECT sha256(convert_to(to_jsonb(t)::text, 'UTF8')) AS h
          FROM public.%I t LIMIT 100001) AS hashes
$query$, relname, relname) END
FROM pg_class c WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p')
ORDER BY relname COLLATE "C"
\gexec
COMMIT;
