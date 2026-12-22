-- This source file is part of the Trove open-source project
-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT

DO $probe$
BEGIN
    IF current_setting('server_version_num') <> '180007'
        OR (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb') IS DISTINCT FROM '2.32.3'
        OR current_setting('timescaledb.max_background_workers') <> '0'
        OR EXISTS (SELECT FROM pg_stat_activity WHERE backend_type LIKE 'TimescaleDB Background%')
        OR position('/extensions/timescaledb-oss/share' IN current_setting('extension_control_path')) = 0
        OR position('/extensions/timescaledb-oss/lib' IN current_setting('dynamic_library_path')) = 0
    THEN
        RAISE EXCEPTION 'Unexpected PostgreSQL, extension, scheduler or CNPG mount configuration';
    END IF;
END;
$probe$;

CREATE TABLE synthetic_measurement (measured_at timestamptz NOT NULL, value integer NOT NULL);
SELECT create_hypertable('synthetic_measurement', by_range('measured_at'));
INSERT INTO synthetic_measurement VALUES (TIMESTAMPTZ '2026-12-13T00:00:00Z', 42);
