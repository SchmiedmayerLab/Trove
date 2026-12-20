-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT
-- Project the fixture user, role, direct grant and persistent session identities.
-- Only counts and fingerprints leave PostgreSQL; session payloads are never read.
WITH subject AS (
    SELECT u.id, u.username, u.enabled
    FROM user_entity u JOIN realm r ON r.id = u.realm_id
    WHERE r.name = 'fixture-realm' AND u.username = 'fixture-subject'
), access_role AS (
    SELECT k.id, k.name
    FROM keycloak_role k JOIN realm r ON r.id = k.realm_id
    WHERE r.name = 'fixture-realm' AND k.name = 'fixture-access' AND NOT k.client_role
), grants AS (
    SELECT m.user_id, m.role_id
    FROM user_role_mapping m JOIN subject u ON u.id = m.user_id
    JOIN access_role k ON k.id = m.role_id
), login_client AS (
    SELECT c.id FROM client c JOIN realm r ON r.id = c.realm_id
    WHERE r.name = 'fixture-realm' AND c.client_id = 'fixture-login'
), sessions AS (
    SELECT s.user_session_id, s.offline_flag
    FROM offline_user_session s JOIN subject u ON u.id = s.user_id
    JOIN realm r ON r.id = s.realm_id WHERE r.name = 'fixture-realm'
), client_records AS (
    SELECT c.user_session_id, c.offline_flag, c.client_id
    FROM offline_client_session c JOIN sessions s
      ON s.user_session_id = c.user_session_id
), login_client_records AS (
    -- Check all records for this dedicated fixture client independently of
    -- user-session rows so a partially completed logout cannot hide an orphan.
    SELECT c.user_session_id, c.offline_flag, c.client_id
    FROM offline_client_session c JOIN login_client l ON l.id = c.client_id
), online_sessions AS (
    SELECT user_session_id FROM sessions WHERE offline_flag = '0'
), client_sessions AS (
    SELECT c.user_session_id, c.client_id
    FROM client_records c JOIN online_sessions s ON s.user_session_id = c.user_session_id
    JOIN login_client l ON l.id = c.client_id WHERE c.offline_flag = '0'
), evidence(category, value) AS (
    SELECT 'identity', jsonb_build_array(id, username)::text FROM subject
    UNION ALL SELECT 'enabled', jsonb_build_array(id)::text FROM subject WHERE enabled
    UNION ALL SELECT 'subject_id', id FROM subject
    UNION ALL SELECT 'role', jsonb_build_array(id, name)::text FROM access_role
    UNION ALL SELECT 'authorization', jsonb_build_array(user_id, role_id)::text FROM grants
    UNION ALL SELECT 'login_client', id FROM login_client
    UNION ALL SELECT 'session', jsonb_build_array(user_session_id, offline_flag)::text FROM sessions
    UNION ALL SELECT 'online_session', user_session_id FROM online_sessions
    UNION ALL SELECT 'client_record', jsonb_build_array(user_session_id, client_id, offline_flag)::text FROM client_records
    UNION ALL SELECT 'client_session', jsonb_build_array(user_session_id, client_id)::text FROM client_sessions
    UNION ALL SELECT 'client_session_id', user_session_id FROM client_sessions
    UNION ALL SELECT 'login_client_record', jsonb_build_array(user_session_id, client_id, offline_flag)::text FROM login_client_records
), categories(category) AS (
    VALUES ('identity'), ('enabled'), ('subject_id'), ('role'), ('authorization'), ('session'),
           ('online_session'), ('client_record'), ('client_session'), ('client_session_id'), ('login_client'), ('login_client_record')
)
SELECT c.category, count(e.value),
    encode(sha256(convert_to(coalesce(string_agg(e.value, E'\n' ORDER BY e.value), ''), 'UTF8')), 'hex')
FROM categories c LEFT JOIN evidence e USING (category)
GROUP BY c.category ORDER BY c.category;
