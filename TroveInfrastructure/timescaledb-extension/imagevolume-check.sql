-- This source file is part of the Trove open-source project
-- SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
-- SPDX-License-Identifier: MIT

DO $probe$
BEGIN
    IF NOT EXISTS (
        SELECT FROM timescaledb_information.hypertables
        WHERE hypertable_schema = 'public' AND hypertable_name = 'synthetic_measurement'
    ) OR NOT EXISTS (
        SELECT FROM timescaledb_information.chunks
        WHERE hypertable_schema = 'public' AND hypertable_name = 'synthetic_measurement'
    ) OR (SELECT array_agg(value ORDER BY measured_at) FROM synthetic_measurement) IS DISTINCT FROM ARRAY[42]
    THEN
        RAISE EXCEPTION 'Synthetic hypertable metadata, chunk, or row mismatch';
    END IF;
END;
$probe$;
